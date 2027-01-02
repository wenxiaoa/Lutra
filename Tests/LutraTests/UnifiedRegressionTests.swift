import Compression
import Foundation
import XCTest
@testable import Lutra

@MainActor
final class UnifiedRegressionTests: XCTestCase {
    private var sandbox: IsolatedTestSandbox!

    override func setUp() async throws {
        try await super.setUp()
        sandbox = try IsolatedTestSandbox(name: "unified")
        OrderedMockURLProtocol.reset()
        DiagnosticsLogger.shared.resetForTesting()
    }

    override func tearDown() async throws {
        OrderedMockURLProtocol.reset()
        DiagnosticsLogger.shared.resetForTesting()
        sandbox?.cleanup()
        sandbox = nil
        try await super.tearDown()
    }

    private func makeProfile(
        id: String = "prof-1",
        name: String = "Test Server",
        host: String = "media.example.invalid",
        userId: String = "u1"
    ) -> SavedServerProfile {
        let base = "https://\(host)"
        return SavedServerProfile(
            id: id,
            name: name,
            primaryURL: base,
            backupURLs: [],
            activeURL: base,
            apiPrefix: "/emby",
            userId: userId,
            username: "tester",
            accessToken: "",
            lastConnectedAt: Date()
        )
    }

    private func seedActiveService(profile: SavedServerProfile? = nil, token: String = "synthetic") throws -> EmbyService {
        let p = profile ?? makeProfile()
        sandbox.credentialStore.seedToken(token, for: p.id)
        sandbox.defaults.set(try JSONEncoder().encode([p]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(p.id, forKey: "emby_active_profile_id")
        return sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
    }

    private func decodeItem(_ json: String) throws -> EmbyItem {
        try JSONDecoder().decode(EmbyItem.self, from: Data(json.utf8))
    }

    private static func makeZip(entries: [(name: String, content: Data, method: UInt16, externalAttrs: UInt32, flags: UInt16)]) -> Data {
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
        func deflateRaw(_ input: Data) -> Data {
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

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let payload = entry.method == 8 ? deflateRaw(entry.content) : entry.content
            let localOffset = UInt32(localParts.count)

            appendU32(&localParts, 0x04034B50)
            appendU16(&localParts, 20)
            appendU16(&localParts, entry.flags)
            appendU16(&localParts, entry.method)
            appendU16(&localParts, 0)
            appendU16(&localParts, 0)
            appendU32(&localParts, 0)
            appendU32(&localParts, UInt32(payload.count))
            appendU32(&localParts, UInt32(entry.content.count))
            appendU16(&localParts, UInt16(nameData.count))
            appendU16(&localParts, 0)
            localParts.append(nameData)
            localParts.append(payload)

            appendU32(&centralParts, 0x02014B50)
            appendU16(&centralParts, 0x031E)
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

    // MARK: - 5 Verbatim M-testAudit Scenarios

    func testAuditFavoriteRollbackAfterProgress() async throws {
        let svc = try seedActiveService()
        let item = try decodeItem(#"{"Id":"e","Name":"Test","Type":"Movie","RunTimeTicks":60000000000}"#)
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            _ = gate.wait(timeout: .now() + 2)
            return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let action = Task { await svc.setFavorite(itemId: "e", favorite: true, itemSnapshot: item) }
        for _ in 0..<200 {
            if svc.favoriteItemIds.contains("e") { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(svc.favoriteItemIds.contains("e"))
        svc.recordLocalPlaybackProgress(item: item, seconds: 120, knownDuration: 6000)
        gate.signal()
        let success = await action.value
        XCTAssertFalse(success)
        XCTAssertFalse(svc.favoriteItemIds.contains("e"), "HTTP 500 must restore not-favorite despite progress update")
    }

    func testAuditEmptyEpisodeListRejectedSeason() async throws {
        let svc = try seedActiveService()
        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let result = await svc.setSeasonPlayedResult(seasonId: "s", episodeIds: [], played: true)
        XCTAssertTrue(result.isTotalFailure)
        XCTAssertFalse(svc.playedItemIds.contains("s"), "Rejected empty season must not stay played")
    }

    func testAuditRejectedWholeSeasonRestoresResumeCard() async throws {
        let service = try seedActiveService()
        let item = try decodeItem(#"{"Id":"ep","Name":"Test","Type":"Episode","RunTimeTicks":60000000000}"#)
        service.recordLocalPlaybackProgress(item: item, seconds: 120, knownDuration: 6000)
        XCTAssertEqual(service.resumeItems.map(\.Id), ["ep"])
        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let result = await service.setSeasonPlayedResult(seasonId: "s", episodeIds: ["ep"], played: true)
        XCTAssertTrue(result.isTotalFailure)
        XCTAssertEqual(service.localPlaybackSnapshots["ep"]?.seconds, 120)
        XCTAssertEqual(service.resumeItems.map(\.Id), ["ep"], "Failed season update must also restore the resume card offline")
    }

    func testAuditAcceptedEmptySeasonDoesNotReportTotalFailure() async throws {
        let service = try seedActiveService()
        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        let result = await service.setSeasonPlayedResult(seasonId: "s", episodeIds: [], played: true)
        XCTAssertFalse(result.isTotalFailure, "A successful season request must not be reported as a total failure")
    }

    func testAuditNoWriteToPreviousSeasonAfterFailedSeasonSwitch() async throws {
        let service = try seedActiveService()
        let series = try decodeItem(#"{"Id":"series","Type":"Series","Name":"Series"}"#)
        let season = try decodeItem(#"{"Id":"s2","Type":"Season","Name":"Season 2"}"#)
        let oldEpisode = try decodeItem(#"{"Id":"s1e1","Type":"Episode","Name":"S1E1","SeasonId":"s1","ParentIndexNumber":1}"#)
        var view = MediaDetailView(item: series, emby: service, onPlay: { _ in }, onOpenItem: { _ in })
        OrderedMockURLProtocol.reset { req in
            let code = req.url!.path.hasSuffix("/PlayedItems/s1e1") ? 204 : 500
            return (HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, Data())
        }
        await view.testAuditMarkSeasonWithStaleList(seriesId: series.Id, season: season, previousEpisodes: [oldEpisode])
        let writes = OrderedMockURLProtocol.snapshotRecordedRequests().filter {
            $0.httpMethod == "POST" && $0.url?.path.hasSuffix("/PlayedItems/s1e1") == true
        }
        XCTAssertEqual(writes.compactMap { $0.url?.path }, [], "Season 2 fallback must never write to Season 1")
        XCTAssertFalse(service.playedItemIds.contains(oldEpisode.Id), "Season 1 must remain unchanged")
    }

    // MARK: - Unique M 1.3.2 & Stage 1 Regressions

    func testClientIdentitySendsCineTV() {
        let header = ClientIdentity.embyAuthorizationHeader(deviceId: "dev-123", token: "tok-abc")
        XCTAssertTrue(header.contains("Client=\"CineTV\""))
        XCTAssertTrue(header.contains("DeviceId=\"dev-123\""))
        XCTAssertTrue(header.contains("Token=\"tok-abc\""))
        XCTAssertTrue(ClientIdentity.userAgent.hasPrefix("Lutra/"))
    }

    func testVersionFileMatchesClientIdentityAndTVOSProjectYml() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let versionContents = try String(contentsOf: repoRoot.appendingPathComponent("VERSION"), encoding: .utf8)
        var values: [String: String] = [:]
        for line in versionContents.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                values[String(parts[0]).trimmingCharacters(in: .whitespaces)] =
                    String(parts[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        XCTAssertEqual(values["LUTRA_VERSION"], ClientIdentity.fallbackVersion)
        XCTAssertEqual(values["LUTRA_BUILD"], ClientIdentity.fallbackBuild)

        let yml = try String(contentsOf: repoRoot.appendingPathComponent("tvOS/project.yml"), encoding: .utf8)
        XCTAssertTrue(yml.contains("MARKETING_VERSION: \"\(ClientIdentity.fallbackVersion)\""))
        XCTAssertTrue(yml.contains("CURRENT_PROJECT_VERSION: \"\(ClientIdentity.fallbackBuild)\""))
    }

    func testDiagnosticsLoggerSanitizesRoutesAndRedactsSecretsAndCapsBuffer() {
        let logger = DiagnosticsLogger.shared
        logger.resetForTesting()

        let sanitizedRoute = DiagnosticsLogger.sanitizeRouteTemplate(
            "https://example.invalid/emby/Users/abc123def456/Items/99887766/PlaybackInfo?api_key=TOPSECRET&UserId=UID"
        )
        XCTAssertEqual(sanitizedRoute, "/emby/Users/{id}/Items/{id}/PlaybackInfo")
        XCTAssertFalse(sanitizedRoute.contains("TOPSECRET"))
        XCTAssertFalse(sanitizedRoute.contains("abc123def456"))
        XCTAssertFalse(sanitizedRoute.contains("99887766"))

        XCTAssertEqual(DiagnosticsLogger.sanitizeRouteTemplate("/Users/u1/PlayedItems/abc12"), "/Users/{id}/PlayedItems/{id}")
        XCTAssertEqual(DiagnosticsLogger.sanitizeRouteTemplate("/Users/u1/FavoriteItems/xyz9"), "/Users/{id}/FavoriteItems/{id}")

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

        let summary = logger.exportSanitizedSummary(engineName: "mpv", bufferProfile: "balanced")
        XCTAssertFalse(summary.contains("SECRETKEY"))
        XCTAssertFalse(summary.contains("user0abcdef"))
        XCTAssertTrue(summary.contains("/Users/{id}/Items/{id}/Resume"))
    }

    func testZipExtractorPrefersASSAndDeflatesSafely() throws {
        let srtBytes = Data("1\n00:00:01,000 --> 00:00:03,000\nHello\n".utf8)
        let assBytes = Data("[Script Info]\nTitle: Test\n[Events]\nDialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,你好世界\n".utf8)
        let zip = Self.makeZip(entries: [
            (name: "movie.srt", content: srtBytes, method: 0, externalAttrs: 0, flags: 0),
            (name: "nested/movie.ass", content: assBytes, method: 8, externalAttrs: 0, flags: 0)
        ])

        let extracted = try ZipArchiveExtractor.extractBestSubtitle(from: zip)
        XCTAssertEqual(extracted.ext, "ass")
        XCTAssertEqual(String(data: extracted.data, encoding: .utf8), String(data: assBytes, encoding: .utf8))
    }

    func testZipExtractorRejectsUnsafeArchives() {
        let payload = Data("hi".utf8)
        XCTAssertThrowsError(try ZipArchiveExtractor.extractBestSubtitle(from: Self.makeZip(entries: [
            (name: "../evil.srt", content: payload, method: 0, externalAttrs: 0, flags: 0)
        ])))
        XCTAssertThrowsError(try ZipArchiveExtractor.extractBestSubtitle(from: Self.makeZip(entries: [
            (name: "/etc/evil.srt", content: payload, method: 0, externalAttrs: 0, flags: 0)
        ])))
        XCTAssertThrowsError(try ZipArchiveExtractor.extractBestSubtitle(from: Self.makeZip(entries: [
            (name: "a\\b.srt", content: payload, method: 0, externalAttrs: 0, flags: 0)
        ])))
        XCTAssertThrowsError(try ZipArchiveExtractor.extractBestSubtitle(from: Self.makeZip(entries: [
            (name: "link.srt", content: payload, method: 0, externalAttrs: (0o120777 << 16), flags: 0)
        ])))
        XCTAssertThrowsError(try ZipArchiveExtractor.extractBestSubtitle(from: Self.makeZip(entries: [
            (name: "secret.srt", content: payload, method: 0, externalAttrs: 0, flags: 0x0001)
        ])))
    }

    func testNextUp400FallsBackToMinimalQuery() async throws {
        let svc = try seedActiveService()
        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            if url.path.contains("/Shows/NextUp") {
                if url.query?.contains("Fields=") == true {
                    return (HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!, Data())
                }
                let body = #"{"Items":[{"Id":"nu-1","Name":"Next Ep","Type":"Episode"}],"TotalRecordCount":1}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"Items":[]}"#.utf8))
        }
        let outcome = await svc.fetchNextUpResult()
        XCTAssertTrue(outcome.didSucceed)
        XCTAssertEqual(outcome.items.map(\.Id), ["nu-1"])
        let nextUpQueries = OrderedMockURLProtocol.snapshotRecordedRequests().filter { $0.url?.path.contains("/Shows/NextUp") == true }
        XCTAssertEqual(nextUpQueries.count, 2)
    }

    func testHomeFetchIgnoresOptionalNextUp400WhenCoreSucceeds() async throws {
        let svc = try seedActiveService()
        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            if url.path.contains("/Shows/NextUp") {
                return (HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path.contains("/Views") {
                let body = #"{"Items":[{"Id":"lib-1","Name":"Movies","Type":"CollectionFolder","CollectionType":"movies"}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            if url.path.contains("/Items/Latest") {
                let body = #"{"Items":[{"Id":"m-1","Name":"Movie 1","Type":"Movie"}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"Items":[]}"#.utf8))
        }
        await svc.fetchHomeContent(force: true)
        XCTAssertNil(svc.errorMessage)
        XCTAssertEqual(svc.latestMovies.map(\.Id), ["m-1"])
    }

    func testHomeFetchSurfacesErrorWhenCoreViewsFail() async throws {
        let svc = try seedActiveService()
        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        await svc.fetchHomeContent(force: true)
        XCTAssertNotNil(svc.errorMessage)
    }

    func testHomeFetchSurfaces401EvenIfOtherShelvesSucceed() async throws {
        let svc = try seedActiveService()
        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            if url.path.contains("/Views") {
                return (HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!, Data())
            }
            let body = #"{"Items":[{"Id":"m-1","Name":"Movie 1","Type":"Movie"}]}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        await svc.fetchHomeContent(force: true)
        XCTAssertTrue(svc.errorMessage?.contains("401") == true)
    }

    func testModelsDeterministicFallbackAndNaNClamping() throws {
        let itemA = try decodeItem(#"{"Name":"NoId","Type":"Movie","ProductionYear":2024,"RunTimeTicks":36000000000}"#)
        let itemB = try decodeItem(#"{"Name":"NoId","Type":"Movie","ProductionYear":2024,"RunTimeTicks":36000000000}"#)
        XCTAssertEqual(itemA.Id, itemB.Id)

        let clampedNaN = itemA.withLocalPosition(seconds: .nan, knownDurationSeconds: 1000)
        XCTAssertEqual(clampedNaN.resumeSeconds, 0)
        let clampedInf = itemA.withLocalPosition(seconds: .infinity, knownDurationSeconds: 1000)
        XCTAssertEqual(clampedInf.resumeSeconds, 0)

        let s1080 = try JSONDecoder().decode(EmbyMediaSource.self, from: Data(#"{"Id":"s1","MediaStreams":[{"Index":0,"Type":"Video","Width":1920,"Height":1080}]}"#.utf8))
        let s4kDV = try JSONDecoder().decode(EmbyMediaSource.self, from: Data(#"{"Id":"s2","MediaStreams":[{"Index":0,"Type":"Video","Width":3840,"Height":2160,"VideoRangeType":"DOVI"}]}"#.utf8))
        XCTAssertEqual(EmbyMediaSource.preferredSource(in: [s1080, s4kDV], matchingSignature: "4K-DOVI")?.Id, "s2")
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
        let specials = try decodeItem(#"{"Id":"s0","Name":"Specials","Type":"Season","IndexNumber":0}"#)
        let s1 = try decodeItem(#"{"Id":"s1","Name":"Season 1","Type":"Season","IndexNumber":1}"#)
        let s3 = try decodeItem(#"{"Id":"s3","Name":"Season 3","Type":"Season","IndexNumber":3}"#)
        let s2 = try decodeItem(#"{"Id":"s2","Name":"Season 2","Type":"Season","IndexNumber":2}"#)

        let list = [s3, specials, s1, s2]
        XCTAssertEqual(CrossSeasonResolver.nextRegularSeason(after: 1, in: list)?.Id, "s2")
        XCTAssertEqual(CrossSeasonResolver.nextRegularSeason(after: 2, in: list)?.Id, "s3")
        XCTAssertNil(CrossSeasonResolver.nextRegularSeason(after: 3, in: list))
        XCTAssertEqual(CrossSeasonResolver.nextRegularSeason(after: 0, in: list)?.Id, "s1")
    }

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

    func testApplyProfileMissingCredentialPreservesActiveSession() throws {
        let a = makeProfile(id: "a", name: "Account A", host: "a.example.invalid", userId: "uA")
        let b = makeProfile(id: "b", name: "Account B", host: "b.example.invalid", userId: "uB")
        let svc = try seedActiveService(profile: a, token: "token-A")
        let stampBefore = svc.currentStamp()

        XCTAssertFalse(svc.applyProfile(b))
        XCTAssertEqual(svc.activeProfileId, "a")
        XCTAssertEqual(svc.currentStamp(), stampBefore)
        XCTAssertEqual(svc.accessToken, "token-A")
        XCTAssertTrue(svc.isLoggedIn)
    }

    // MARK: - Stage 4 Playback Event Ordering & Hardening

    func testPlaybackSessionEventsReturnBoolAndLogSanitizedDiagnostics() async throws {
        let svc = try seedActiveService(token: "SUPER_SECRET_TOKEN")
        OrderedMockURLProtocol.reset { req in
            let code = req.url!.path.hasSuffix("/Stopped") ? 500 : 204
            return (HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, Data())
        }

        let startOK = await svc.reportPlaybackStart(itemId: "m1", mediaSourceId: "ms1", playSessionId: "ps1", positionTicks: 0)
        XCTAssertTrue(startOK)

        let stopOK = await svc.reportPlaybackStopped(itemId: "m1", mediaSourceId: "ms1", playSessionId: "ps1", positionTicks: 1000)
        XCTAssertFalse(stopOK)

        let summary = DiagnosticsLogger.shared.exportSanitizedSummary(engineName: "mpv", bufferProfile: "balanced")
        XCTAssertTrue(summary.contains("/Sessions/Playing/Stopped"))
        XCTAssertTrue(summary.contains("HTTP 500"))
        XCTAssertFalse(summary.contains("SUPER_SECRET_TOKEN"))
        XCTAssertFalse(summary.contains("media.example.invalid"))
    }

    func testPlaybackStartConfirmedOnlyOnSuccessWhileInFlightStillAllowsStop() async throws {
        let svc = try seedActiveService()
        let lifecycle = PlayerSessionLifecycle()
        _ = lifecycle.beginSession(stamp: svc.currentStamp())
        lifecycle.markStartInFlight()

        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let failedStart = await svc.reportPlaybackStart(itemId: "m1", mediaSourceId: "ms1", playSessionId: "ps1", positionTicks: 0)
        XCTAssertFalse(failedStart)
        if failedStart { lifecycle.markStartConfirmed() }
        XCTAssertFalse(lifecycle.hasReportedStart)
        XCTAssertTrue(lifecycle.startPendingOrSent)
        XCTAssertTrue(lifecycle.consumeStopEligibility())
        XCTAssertFalse(lifecycle.consumeStopEligibility())
    }

    // MARK: - v1.3.3 Two-Tier Subtitle Size Preset & Migration

    func testSubtitleSizePresetDefaultsAndMigration() {
        XCTAssertEqual(SubtitleSizePreset.allCases.count, 2)
        XCTAssertEqual(SubtitleSizePreset.defaultPreset, .large)
        XCTAssertEqual(SubtitleSizePreset.normal.scale, 1.22, accuracy: 0.001)
        XCTAssertEqual(SubtitleSizePreset.large.scale, 1.45, accuracy: 0.001)
        XCTAssertEqual(SubtitleSizePreset.resolved(fromStoredScale: nil), .large)
        XCTAssertEqual(SubtitleSizePreset.resolved(fromStoredScale: 0.82), .large)
        XCTAssertEqual(SubtitleSizePreset.resolved(fromStoredScale: 1.0), .large)
        XCTAssertEqual(SubtitleSizePreset.resolved(fromStoredScale: 1.22), .normal)
        XCTAssertEqual(SubtitleSizePreset.resolved(fromStoredScale: 1.45), .large)
    }

    func testBundledTVOSSubtitleFontAndProjectYml() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let fontURL = repoRoot.appendingPathComponent("tvOS/Resources/SubFonts/NotoSansSC-Medium.otf")
        let attrs = try FileManager.default.attributesOfItem(atPath: fontURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        XCTAssertGreaterThan(size, 1_000_000, "Bundled tvOS Noto Sans SC Medium font must be present and > 1 MB")

        let yml = try String(contentsOf: repoRoot.appendingPathComponent("tvOS/project.yml"), encoding: .utf8)
        XCTAssertTrue(yml.contains("path: Resources/SubFonts"))
        XCTAssertTrue(yml.contains("type: folder"))
    }
}

extension UnifiedRegressionTests {
    func testReview133SeasonOwnershipOfFreshResponse() async throws {
        let svc = try seedActiveService()
        let series = try decodeItem(#"{"Id":"series","Type":"Series","Name":"Series"}"#)
        let season = try decodeItem(#"{"Id":"s2","Type":"Season","Name":"S2"}"#)
        let view = MediaDetailView(item: series, emby: svc, onPlay: { _ in }, onOpenItem: { _ in })
        OrderedMockURLProtocol.reset { req in
            let path = req.url!.path
            let episodes = path.hasSuffix("/Episodes")
            let code = episodes ? 200 : path.hasSuffix("/PlayedItems/s1e1") ? 204 : 500
            let json = #"{"Items":[{"Id":"s1e1","Type":"Episode","SeasonId":"s1","SeriesId":"series","Name":"S1E1"}],"TotalRecordCount":1}"#
            return (HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, episodes ? Data(json.utf8) : Data())
        }
        await view.testAuditMarkOtherSeason(seriesId: "series", season: season)
        let requests = OrderedMockURLProtocol.snapshotRecordedRequests()
        XCTAssertTrue(requests.contains { $0.url?.query?.contains("SeasonId=s2") == true })
        let wrongWrites = requests.filter { $0.httpMethod == "POST" && $0.url?.path.hasSuffix("/PlayedItems/s1e1") == true }
        XCTAssertEqual(wrongWrites.compactMap { $0.url?.path }, [], "Fresh response with wrong SeasonId must not produce cross-season POST")
        XCTAssertFalse(svc.playedItemIds.contains("s1e1"))
    }

    func testReview133SeasonFallbackMustRespectLaterUnplayed() async throws {
        let svc = try seedActiveService()
        let entered = expectation(description: "Season call in flight")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            let season = req.url!.path.hasSuffix("/PlayedItems/s")
            if season {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: season ? 500 : 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        let first = Task { await svc.setSeasonPlayed(seasonId: "s", episodeIds: ["ep"], played: true) }
        await fulfillment(of: [entered], timeout: 3)
        let newer = await svc.setPlayed(itemId: "ep", played: false)
        XCTAssertTrue(newer)
        gate.signal()
        _ = await first.value
        let sequence = OrderedMockURLProtocol.snapshotRecordedRequests().filter { $0.url?.path.hasSuffix("/PlayedItems/ep") == true }.compactMap(\.httpMethod)
        XCTAssertEqual(sequence, ["DELETE"], "An older fallback must not undo the successful newer unplayed action")
        XCTAssertFalse(svc.playedItemIds.contains("ep"))
    }

    func testReview133CancelSeasonOnSameAccount() async throws {
        let svc = try seedActiveService()
        let entered = expectation(description: "Season call in flight")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            if req.url!.path.hasSuffix("/PlayedItems/s") {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let action = Task { await svc.setSeasonPlayed(seasonId: "s", episodeIds: ["ep"], played: true) }
        await fulfillment(of: [entered], timeout: 3)
        action.cancel()
        gate.signal()
        let result = await action.value
        XCTAssertFalse(result)
        XCTAssertTrue(svc.playedItemIds.isEmpty, "Cancelled action still marked played: \(svc.playedItemIds.sorted())")
    }

    func testReview133SourceChoiceMustNotSilentlyChange() async throws {
        let svc = try seedActiveService()
        let item = try decodeItem(#"{"Id":"movie","Type":"Movie","Name":"Test","MediaSources":[{"Id":"A"},{"Id":"B"}]}"#)
        OrderedMockURLProtocol.reset { req in
            let json = #"{"MediaSources":[{"Id":"A","Container":"mkv"}],"PlaySessionId":"session"}"#
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        let resolved = await svc.resolvePlaybackStream(for: item, preferredMediaSourceId: "B", useUniversalEngine: true)
        XCTAssertTrue(OrderedMockURLProtocol.snapshotRecordedRequests().contains { $0.url?.query?.contains("MediaSourceId=B") == true })
        XCTAssertNotEqual(resolved?.mediaSource?.Id, "A", "Asked for B but resolver returned A without confirmation")
    }
}

extension UnifiedRegressionTests {
    // White-box wiring check. Reads the actual AVPlayer argument and replays the
    // two production generation transitions. No AVPlayer, media or GUI required.
    func testReview133MacAVGenerationPassedAtCallSite() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let code = try String(contentsOf: root.appendingPathComponent("Sources/Lutra/Views/Player/CinemaPlayerView.swift"), encoding: .utf8)
        let lines = code.split(separator: "\n")
        let call = try XCTUnwrap(lines.first { $0.contains("await startAVPlayer(resolved:") })
        let expr = try XCTUnwrap(call.components(separatedBy: "sessionGeneration: ").last?.dropLast())
        let life = PlayerSessionLifecycle()
        let transition = try XCTUnwrap(life.beginTransition())
        let active = life.beginSession(stamp: nil)
        let values = ["sessionGen": transition, "activeGen": active]
        let arg = try XCTUnwrap(values[String(expr)])
        XCTAssertTrue(life.isCurrent(arg), "AVPlayer received generation \(arg), expected active generation \(active)")
        XCTAssertFalse(code.contains("sessionGeneration: activeGen)\n            guard sessionLifecycle.isCurrent(sessionGen)"), "Update the post-call guard too")
    }

    func testReview133PlayedItemWithResidualProgress() throws {
        let svc = try seedActiveService()
        let original = try decodeItem(#"{"Id":"movie","Type":"Movie","Name":"Test","RunTimeTicks":72000000000,"UserData":{"Played":true,"IsFavorite":false,"PlaybackPositionTicks":18000000000}}"#)
        let target = svc.overlayLiveUserData(on: original)
        XCTAssertTrue(svc.isEffectivelyPlayed(target))
        XCTAssertEqual(target.resumeSeconds, 0, "An already-watched item without an explicit resume choice must not carry a stale start position")
    }

    func testReview133TwoFailedFavoriteActions() async throws {
        let svc = try seedActiveService()
        let item = try decodeItem(#"{"Id":"movie","Type":"Movie","Name":"Test","UserData":{"IsFavorite":false}}"#)
        let entered = expectation(description: "Favorite POST started")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            if req.httpMethod == "POST" {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let first = Task { await svc.setFavorite(itemId: item.Id, favorite: true, itemSnapshot: item) }
        await fulfillment(of: [entered], timeout: 3)
        let secondResult = await svc.setFavorite(itemId: item.Id, favorite: false, itemSnapshot: item)
        gate.signal()
        let firstResult = await first.value
        XCTAssertFalse(firstResult)
        XCTAssertFalse(secondResult)
        XCTAssertFalse(svc.favoriteItemIds.contains(item.Id), "Both writes failed but the original non-favorite became a favorite")
    }

    // MARK: - v1.3.4 Additional Behavioral Regression Tests

    func testFavoriteRaceFirstSucceedsAfterSecondFails() async throws {
        let svc = try seedActiveService()
        let item = try decodeItem(#"{"Id":"movie-race","Type":"Movie","Name":"Race","UserData":{"IsFavorite":false}}"#)
        let entered = expectation(description: "Favorite POST started")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            if req.httpMethod == "POST" {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
                return (HTTPURLResponse(url: req.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let first = Task { await svc.setFavorite(itemId: item.Id, favorite: true, itemSnapshot: item) }
        await fulfillment(of: [entered], timeout: 3)
        let secondResult = await svc.setFavorite(itemId: item.Id, favorite: false, itemSnapshot: item)
        XCTAssertFalse(secondResult)
        XCTAssertFalse(svc.favoriteItemIds.contains(item.Id))
        gate.signal()
        let firstResult = await first.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(svc.favoriteItemIds.contains(item.Id), "Confirmed server favorite=true must reconcile local state after newer DELETE failed")
    }

    func testResolvePlaybackStreamPreservesAllMediaSourcesOnSingleSourceResponse() async throws {
        let svc = try seedActiveService()
        let item = try decodeItem(#"{"Id":"movie-multi","Type":"Movie","Name":"Multi","MediaSources":[{"Id":"A"},{"Id":"B"}]}"#)
        OrderedMockURLProtocol.reset { req in
            let json = #"{"MediaSources":[{"Id":"B","Container":"mkv"}],"PlaySessionId":"session-b"}"#
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        let resolved = await svc.resolvePlaybackStream(for: item, preferredMediaSourceId: "B", useUniversalEngine: true)
        XCTAssertEqual(resolved?.mediaSource?.Id, "B")
        let ids = Set(resolved?.allMediaSources.map(\.Id) ?? [])
        XCTAssertEqual(ids, Set(["A", "B"]), "Single-source PlaybackInfo must not drop other known MediaSources")
    }

    func testASSTrackDetectionWithURLQueryParameters() {
        let track = MPVTrackItem(
            id: 7,
            type: "sub",
            title: "External ZH",
            lang: "chi",
            codec: "",
            externalFilename: "https://example.com/Videos/sub.ass?api_key=abc#frag",
            isSelected: false,
            isExternal: true
        )
        XCTAssertTrue(track.isASSTrack)
    }

    func testFetchLibraryPageResultDistinguishesFailureFromEmpty() async throws {
        let svc = try seedActiveService()
        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let failed = await svc.fetchLibraryPageResult(parentId: "lib-1")
        XCTAssertFalse(failed.didSucceed)
        XCTAssertTrue(failed.items.isEmpty)

        OrderedMockURLProtocol.reset { req in
            let json = #"{"Items":[],"TotalRecordCount":0}"#
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        let empty = await svc.fetchLibraryPageResult(parentId: "lib-1")
        XCTAssertTrue(empty.didSucceed)
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertEqual(empty.total, 0)
    }

    func testTVOSLicenseAndFontBundledInProjectYml() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let licenseURL = repoRoot.appendingPathComponent("tvOS/Resources/Licenses/OFL-NotoSansSC.txt")
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: licenseURL.path))
        let yml = try String(contentsOf: repoRoot.appendingPathComponent("tvOS/project.yml"), encoding: .utf8)
        XCTAssertTrue(yml.contains("path: Resources/SubFonts"))
        XCTAssertTrue(yml.contains("path: Resources/Licenses/OFL-NotoSansSC.txt"))
    }
}

extension UnifiedRegressionTests {
    func testReview134RecheckMustMatchEpisodeID() async throws {
        let svc = try seedActiveService()
        let series = try decodeItem(#"{"Id":"series","Type":"Series","Name":"Series"}"#)
        let season = try decodeItem(#"{"Id":"s2","Type":"Season","Name":"S2"}"#)
        let view = MediaDetailView(item: series, emby: svc, onPlay: { _ in }, onOpenItem: { _ in })
        OrderedMockURLProtocol.reset { req in
            let path = req.url!.path
            let episodes = path.hasSuffix("/Episodes")
            if path.hasSuffix("/Items/s1e1") {
                let other = #"{"Id":"s2e1","Type":"Episode","SeasonId":"s2","SeriesId":"series","Name":"S2E1"}"#
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(other.utf8))
            }
            let code = episodes ? 200 : path.hasSuffix("/PlayedItems/s1e1") ? 204 : 500
            let json = #"{"Items":[{"Id":"s1e1","Type":"Episode","SeriesId":"series","Name":"S1E1"}],"TotalRecordCount":1}"#
            return (HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, episodes ? Data(json.utf8) : Data())
        }
        await view.testAuditMarkOtherSeason(seriesId: "series", season: season)
        let requests = OrderedMockURLProtocol.snapshotRecordedRequests()
        XCTAssertTrue(requests.contains { $0.url?.query?.contains("SeasonId=s2") == true })
        XCTAssertTrue(requests.contains { $0.url?.path.hasSuffix("/Items/s1e1") == true })
        let wrongWrites = requests.filter { $0.httpMethod == "POST" && $0.url?.path.hasSuffix("/PlayedItems/s1e1") == true }
        XCTAssertEqual(wrongWrites.compactMap { $0.url?.path }, [], "Recheck returning another episode ID must not produce cross-season POST")
        XCTAssertFalse(svc.playedItemIds.contains("s1e1"))
    }

    func testReview134SeasonAggregateAfterLaterUnplayed() async throws {
        let svc = try seedActiveService()
        let entered = expectation(description: "Season call in flight")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            let season = req.url!.path.hasSuffix("/PlayedItems/s")
            if season {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: season ? 500 : 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        let first = Task { await svc.setSeasonPlayed(seasonId: "s", episodeIds: ["ep"], played: true) }
        await fulfillment(of: [entered], timeout: 3)
        let newer = await svc.setPlayed(itemId: "ep", played: false)
        XCTAssertTrue(newer)
        gate.signal()
        _ = await first.value
        let sequence = OrderedMockURLProtocol.snapshotRecordedRequests().filter { $0.url?.path.hasSuffix("/PlayedItems/ep") == true }.compactMap(\.httpMethod)
        XCTAssertEqual(sequence, ["DELETE"], "An older fallback must not undo the successful newer unplayed action")
        XCTAssertFalse(svc.playedItemIds.contains("ep"))
        XCTAssertFalse(svc.playedItemIds.contains("s"), "Sole episode unplayed but season still marked played")
    }

    func testReview134SourceWhenPlaybackInfoFails() async throws {
        let svc = try seedActiveService()
        let item = try decodeItem(#"{"Id":"movie","Type":"Movie","Name":"Test","MediaSources":[{"Id":"A"},{"Id":"B"}]}"#)
        OrderedMockURLProtocol.reset { req in
            let json = #"{}"#
            return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        let resolved = await svc.resolvePlaybackStream(for: item, preferredMediaSourceId: "B", useUniversalEngine: true)
        XCTAssertTrue(OrderedMockURLProtocol.snapshotRecordedRequests().contains { $0.url?.query?.contains("MediaSourceId=B") == true })
        XCTAssertNil(resolved?.mediaSource?.Id, "Stale B still passes the manual switch check despite failed or empty PlaybackInfo")
    }

    func testReview134SourceWhenPlaybackInfoEmpty() async throws {
        let svc = try seedActiveService()
        let item = try decodeItem(#"{"Id":"movie","Type":"Movie","Name":"Test","MediaSources":[{"Id":"A"},{"Id":"B"}]}"#)
        OrderedMockURLProtocol.reset { req in
            let json = #"{"MediaSources":[]}"#
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        let resolved = await svc.resolvePlaybackStream(for: item, preferredMediaSourceId: "B", useUniversalEngine: true)
        XCTAssertTrue(OrderedMockURLProtocol.snapshotRecordedRequests().contains { $0.url?.query?.contains("MediaSourceId=B") == true })
        XCTAssertNil(resolved?.mediaSource?.Id, "Stale B still passes the manual switch check despite failed or empty PlaybackInfo")
    }

    // MARK: - v1.3.5 Additional Behavioral Regression Tests

    func testFetchItemDetailRejectsMismatchedIDWithoutContaminatingCacheOrUserData() async throws {
        let svc = try seedActiveService()
        OrderedMockURLProtocol.reset { req in
            let wrong = #"{"Id":"s2e1","Type":"Episode","SeasonId":"s2","SeriesId":"series","Name":"Wrong","UserData":{"Played":true,"IsFavorite":true}}"#
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(wrong.utf8))
        }
        let detail = await svc.fetchItemDetail(itemId: "s1e1")
        XCTAssertNil(detail)
        XCTAssertFalse(svc.playedItemIds.contains("s2e1"))
        XCTAssertFalse(svc.favoriteItemIds.contains("s2e1"))
        XCTAssertNil(svc.movieDetailMemoryCache["s2e1"])
        XCTAssertNil(svc.movieDetailMemoryCache["s1e1"])
    }

    func testLegitimateMissingSeasonIdRecheckSucceedsWhenIDAndSeasonMatch() async throws {
        let svc = try seedActiveService()
        let stamp = try XCTUnwrap(svc.currentStamp())
        let missingSeasonEp = try decodeItem(#"{"Id":"s2e1","Type":"Episode","SeriesId":"series","Name":"S2E1"}"#)
        OrderedMockURLProtocol.reset { req in
            let body = #"{"Id":"s2e1","Type":"Episode","SeasonId":"s2","SeriesId":"series","Name":"S2E1"}"#
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let verified = await svc.verifySeasonEpisodeIdsForMutation(
            [missingSeasonEp],
            expectedSeriesId: "series",
            expectedSeasonId: "s2",
            stamp: stamp
        )
        XCTAssertEqual(verified, ["s2e1"])
    }

    func testMultiEpisodeSeasonAggregateUnmarksSeasonWhenOneEpisodeSupersededUnplayed() async throws {
        let svc = try seedActiveService()
        let entered = expectation(description: "Season call in flight")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            let season = req.url!.path.hasSuffix("/PlayedItems/s")
            if season {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: season ? 500 : 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        let first = Task { await svc.setSeasonPlayed(seasonId: "s", episodeIds: ["ep1", "ep2"], played: true) }
        await fulfillment(of: [entered], timeout: 3)
        let newer = await svc.setPlayed(itemId: "ep2", played: false)
        XCTAssertTrue(newer)
        gate.signal()
        _ = await first.value
        XCTAssertTrue(svc.playedItemIds.contains("ep1"))
        XCTAssertFalse(svc.playedItemIds.contains("ep2"))
        XCTAssertFalse(svc.playedItemIds.contains("s"), "Season must not stay played when ep2 was superseded unplayed")
    }

    func testAutomaticInitialResolveAllowsDirectPlayFallbackWhenPlaybackInfoFails() async throws {
        let svc = try seedActiveService()
        let item = try decodeItem(#"{"Id":"movie-auto","Type":"Movie","Name":"Auto","MediaSources":[{"Id":"A","Container":"mkv"}]}"#)
        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        let resolvedAuto = await svc.resolvePlaybackStream(for: item, preferredMediaSourceId: nil, useUniversalEngine: true)
        XCTAssertEqual(resolvedAuto?.mediaSource?.Id, "A")
        let resolvedNonStrict = await svc.resolvePlaybackStream(for: item, preferredMediaSourceId: "A", useUniversalEngine: true, requireConfirmedSource: false)
        XCTAssertEqual(resolvedNonStrict?.mediaSource?.Id, "A")
    }

    func testSourceSwitchGateDiscardsLateSelectionAndCrossEpisodeResult() {
        var gate = SourceSwitchGate()
        let stampA = SessionStamp(profileID: "p1", epoch: 1)
        let stampB = SessionStamp(profileID: "p2", epoch: 2)
        let ticketB = gate.begin(itemId: "ep1", sessionGeneration: 1, stamp: stampA)
        let ticketC = gate.begin(itemId: "ep1", sessionGeneration: 1, stamp: stampA)
        XCTAssertFalse(gate.isValid(ticketB, currentItemId: "ep1", currentSessionGeneration: 1, currentStamp: stampA))
        XCTAssertTrue(gate.isValid(ticketC, currentItemId: "ep1", currentSessionGeneration: 1, currentStamp: stampA))
        XCTAssertFalse(gate.isValid(ticketC, currentItemId: "ep2", currentSessionGeneration: 1, currentStamp: stampA))
        XCTAssertFalse(gate.isValid(ticketC, currentItemId: "ep1", currentSessionGeneration: 2, currentStamp: stampA))
        XCTAssertFalse(gate.isValid(ticketC, currentItemId: "ep1", currentSessionGeneration: 1, currentStamp: stampB))
        gate.invalidate()
        XCTAssertFalse(gate.isValid(ticketC, currentItemId: "ep1", currentSessionGeneration: 1, currentStamp: stampA))
    }

    func testReconnectStopPolicyStopsDifferentSessionAndPreservesSameSession() {
        XCTAssertTrue(PlayerSessionLifecycle.shouldDispatchReconnectStop(previousPlaySessionId: "s1", newPlaySessionId: "s2"))
        XCTAssertFalse(PlayerSessionLifecycle.shouldDispatchReconnectStop(previousPlaySessionId: "s1", newPlaySessionId: "s1"))
        XCTAssertTrue(PlayerSessionLifecycle.shouldDispatchReconnectStop(previousPlaySessionId: "s1", newPlaySessionId: nil))
        XCTAssertTrue(PlayerSessionLifecycle.shouldDispatchReconnectStop(previousPlaySessionId: nil, newPlaySessionId: "s2"))
    }

    func testSubtitleSelectionPolicyRespectsDisableAndPreferredEnglishOverChineseExternal() {
        XCTAssertFalse(SubtitleSelectionPolicy.shouldAutoSelectExternalSubtitle(
            trackLang: "chi",
            preferSubDisabled: true,
            hasSavedLocalSubtitle: false,
            preferredSubLang: nil,
            alreadySelectedExternal: false
        ))
        XCTAssertFalse(SubtitleSelectionPolicy.shouldAutoSelectExternalSubtitle(
            trackLang: "chi",
            preferSubDisabled: false,
            hasSavedLocalSubtitle: true,
            preferredSubLang: nil,
            alreadySelectedExternal: false
        ))
        XCTAssertFalse(SubtitleSelectionPolicy.shouldAutoSelectExternalSubtitle(
            trackLang: "chi",
            preferSubDisabled: false,
            hasSavedLocalSubtitle: false,
            preferredSubLang: "eng",
            alreadySelectedExternal: false
        ))
        XCTAssertTrue(SubtitleSelectionPolicy.shouldAutoSelectExternalSubtitle(
            trackLang: "en",
            preferSubDisabled: false,
            hasSavedLocalSubtitle: false,
            preferredSubLang: "eng",
            alreadySelectedExternal: false
        ))
        XCTAssertTrue(SubtitleSelectionPolicy.shouldAutoSelectExternalSubtitle(
            trackLang: "chi",
            preferSubDisabled: false,
            hasSavedLocalSubtitle: false,
            preferredSubLang: nil,
            alreadySelectedExternal: false
        ))
    }
}

extension UnifiedRegressionTests {
    func testReview135BothSeasonAndOverrideFail() async throws {
        let svc = try seedActiveService()
        let entered = expectation(description: "Season pending")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            if req.url!.path.hasSuffix("/PlayedItems/s") {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        XCTAssertTrue(svc.playedItemIds.isEmpty)
        let season = Task { await svc.setSeasonPlayed(seasonId: "s", episodeIds: ["ep"], played: true) }
        await fulfillment(of: [entered], timeout: 3)
        let overrideOK = await svc.setPlayed(itemId: "ep", played: false)
        gate.signal()
        _ = await season.value
        XCTAssertFalse(overrideOK)
        XCTAssertEqual(svc.playedItemIds.sorted(), [], "Neither write succeeded. Restore the original season and episode.")
    }

    func testReview135OverrideFailsAfterSeasonSucceeds() async throws {
        let svc = try seedActiveService()
        let entered = expectation(description: "Season pending")
        let overrideEntered = expectation(description: "Episode pending")
        let gate = DispatchSemaphore(value: 0)
        let overrideGate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            let isSeason = req.url!.path.hasSuffix("/PlayedItems/s")
            if isSeason {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            } else if req.url!.path.hasSuffix("/PlayedItems/ep") && req.httpMethod == "DELETE" {
                overrideEntered.fulfill()
                _ = overrideGate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: isSeason ? 204 : 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let season = Task { await svc.setSeasonPlayed(seasonId: "s", episodeIds: ["ep"], played: true) }
        await fulfillment(of: [entered], timeout: 3)
        let overrideTask = Task { await svc.setPlayed(itemId: "ep", played: false) }
        await fulfillment(of: [overrideEntered], timeout: 3)
        gate.signal()
        _ = await season.value
        overrideGate.signal()
        let overrideOK = await overrideTask.value
        XCTAssertFalse(overrideOK)
        XCTAssertEqual(svc.playedItemIds.sorted(), ["ep","s"], "Successful whole season plus rejected override must leave both played.")
    }

    func testReview135OverrideDuringInFlightFallback() async throws {
        let svc = try seedActiveService()
        let sent = expectation(description: "Fallback POST started")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            let ep = req.url!.path.hasSuffix("/PlayedItems/ep")
            if ep && req.httpMethod == "POST" {
                sent.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: ep ? 204 : 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let season = Task { await svc.setSeasonPlayed(seasonId: "s", episodeIds: ["ep"], played: true) }
        await fulfillment(of: [sent], timeout: 3)
        let overrideOK = await svc.setPlayed(itemId: "ep", played: false)
        gate.signal()
        _ = await season.value
        XCTAssertTrue(overrideOK)
        XCTAssertEqual(svc.playedItemIds.sorted(), [], "Only episode is unplayed. A late fallback acknowledgement must not mark the entire season.")
    }

    // A white-box replay of the current task ownership, not a GUI test.
    func testReview135MacManualSwitchCanSendStop() async throws {
        let svc = try seedActiveService()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let code = try String(contentsOf: root.appendingPathComponent("Sources/Lutra/Views/Player/CinemaPlayerView.swift"), encoding: .utf8)
        let from = try XCTUnwrap(code.range(of: "private func switchMediaSourceSafely("))
        let prepare = try XCTUnwrap(code.range(of: "private func prepareAndStartPlayback(", range: from.upperBound..<code.endIndex))
        let stop = try XCTUnwrap(code.range(of: "await emby.reportPlaybackStopped(", range: prepare.upperBound..<code.endIndex))
        let entry = code[from.upperBound..<prepare.lowerBound]
        let startup = code[prepare.upperBound..<stop.lowerBound]
        XCTAssertTrue(code.contains("sourceSwitchTask = Task { await switchMediaSourceSafely("))
        XCTAssertTrue(entry.contains("await prepareAndStartPlayback("))
        let cancelsSelf = !entry.contains("sourceSwitchTask = nil") && startup.contains("sourceSwitchTask?.cancel()")
        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        let control = await svc.reportPlaybackStopped(itemId: "movie", mediaSourceId: "A", playSessionId: "control", positionTicks: 100)
        XCTAssertTrue(control)
        let attempt = Task { @MainActor in
            if cancelsSelf { withUnsafeCurrentTask { $0?.cancel() } }
            return await svc.reportPlaybackStopped(itemId: "movie", mediaSourceId: "A", playSessionId: "old", positionTicks: 100)
        }
        let sent = await attempt.value
        let count = OrderedMockURLProtocol.snapshotRecordedRequests().filter { $0.url?.path.hasSuffix("/Sessions/Playing/Stopped") == true }.count
        XCTAssertTrue(sent, "Old-session Stop failed. Observed Stop requests including one successful control: \(count)")
    }

    // MARK: - v1.3.6 Additional Behavioral Regression Tests

    func testPlayedRaceOverrideFailsBeforeSeasonSucceedsLeavesBothPlayed() async throws {
        let svc = try seedActiveService()
        let seasonEntered = expectation(description: "Season pending")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            let isSeason = req.url!.path.hasSuffix("/PlayedItems/s")
            if isSeason {
                seasonEntered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: isSeason ? 204 : 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let season = Task { await svc.setSeasonPlayed(seasonId: "s", episodeIds: ["ep"], played: true) }
        await fulfillment(of: [seasonEntered], timeout: 3)
        let overrideOK = await svc.setPlayed(itemId: "ep", played: false)
        XCTAssertFalse(overrideOK)
        gate.signal()
        _ = await season.value
        XCTAssertEqual(svc.playedItemIds.sorted(), ["ep", "s"], "Rejected override before succeeding season must reconcile both to played.")
    }

    func testMultiEpisodeSeasonAndFailedOverridePreservesSeasonAggregate() async throws {
        let svc = try seedActiveService()
        let seasonEntered = expectation(description: "Season pending")
        let overrideEntered = expectation(description: "Episode override pending")
        let gate = DispatchSemaphore(value: 0)
        let overrideGate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            let isSeason = req.url!.path.hasSuffix("/PlayedItems/s")
            if isSeason {
                seasonEntered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            } else if req.url!.path.hasSuffix("/PlayedItems/ep2") && req.httpMethod == "DELETE" {
                overrideEntered.fulfill()
                _ = overrideGate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: isSeason ? 204 : 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let season = Task { await svc.setSeasonPlayed(seasonId: "s", episodeIds: ["ep1", "ep2"], played: true) }
        await fulfillment(of: [seasonEntered], timeout: 3)
        let overrideTask = Task { await svc.setPlayed(itemId: "ep2", played: false) }
        await fulfillment(of: [overrideEntered], timeout: 3)
        gate.signal()
        _ = await season.value
        overrideGate.signal()
        let overrideOK = await overrideTask.value
        XCTAssertFalse(overrideOK)
        XCTAssertEqual(svc.playedItemIds.sorted(), ["ep1", "ep2", "s"])
    }

    func testManualSourceSwitchStopAndStartLifecycleSequence() async throws {
        let svc = try seedActiveService()
        let item = try decodeItem(#"{"Id":"movie-sw","Type":"Movie","Name":"Switch","MediaSources":[{"Id":"A"},{"Id":"B"},{"Id":"C"}]}"#)
        OrderedMockURLProtocol.reset { req in
            let path = req.url!.path
            if path.hasSuffix("/PlaybackInfo") {
                if req.url?.query?.contains("MediaSourceId=B") == true {
                    return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
                }
                let json = #"{"MediaSources":[{"Id":"C","Container":"mkv"}],"PlaySessionId":"session-c"}"#
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        var gate = SourceSwitchGate()
        let stamp = svc.currentStamp()
        let ticketB = gate.begin(itemId: item.Id, sessionGeneration: 1, stamp: stamp)
        let failedB = await svc.resolvePlaybackStream(for: item, preferredMediaSourceId: "B", useUniversalEngine: true, requireConfirmedSource: true)
        XCTAssertNil(failedB)
        let ticketC = gate.begin(itemId: item.Id, sessionGeneration: 1, stamp: stamp)
        XCTAssertFalse(gate.isValid(ticketB, currentItemId: item.Id, currentSessionGeneration: 1, currentStamp: stamp))
        let resolvedC = await svc.resolvePlaybackStream(for: item, preferredMediaSourceId: "C", useUniversalEngine: true, requireConfirmedSource: true)
        XCTAssertEqual(resolvedC?.mediaSource?.Id, "C")
        XCTAssertTrue(gate.isValid(ticketC, currentItemId: item.Id, currentSessionGeneration: 1, currentStamp: stamp))
        gate.invalidate()

        let stopOK = await Task { @MainActor in
            await svc.reportPlaybackStopped(itemId: item.Id, mediaSourceId: "A", playSessionId: "session-a", positionTicks: 500, stamp: stamp)
        }.value
        let startOK = await svc.reportPlaybackStart(itemId: item.Id, mediaSourceId: "C", playSessionId: resolvedC?.playSessionId, positionTicks: 500, playMethod: .directPlay, stamp: stamp)
        XCTAssertTrue(stopOK)
        XCTAssertTrue(startOK)

        let reqs = OrderedMockURLProtocol.snapshotRecordedRequests()
        XCTAssertEqual(reqs.filter { $0.url?.path.hasSuffix("/Sessions/Playing/Stopped") == true }.count, 1)
        XCTAssertEqual(reqs.filter { $0.url?.path.hasSuffix("/Sessions/Playing") == true }.count, 1)
    }
}

extension UnifiedRegressionTests {
    func testHealth136NewerRejectedOverrideMustNotRestorePreSeasonProgress() async throws {
        let svc = try seedActiveService()
        let ep = try decodeItem(#"{"Id":"ep","Name":"Episode","Type":"Episode","SeriesId":"show","SeasonId":"s","RunTimeTicks":18000000000}"#)
        svc.recordLocalPlaybackProgress(item: ep, seconds: 240, knownDuration: 1800)
        XCTAssertEqual(svc.overlayLiveUserData(on: ep).resumeSeconds, 240, accuracy: 0.1)
        let seasonEntered = expectation(description: "Season in flight")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            let season = req.url!.path.hasSuffix("/PlayedItems/s")
            if season {
                seasonEntered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: season ? 204 : 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let marking = Task { await svc.setSeasonPlayed(seasonId: "s", episodeIds: ["ep"], played: true) }
        await fulfillment(of: [seasonEntered], timeout: 3)
        let overrideOK = await svc.setPlayed(itemId: "ep", played: false)
        gate.signal()
        _ = await marking.value
        XCTAssertFalse(overrideOK)
        XCTAssertEqual(svc.playedItemIds.sorted(), ["ep", "s"])
        XCTAssertTrue(svc.isEffectivelyPlayed(ep), "Card must agree with confirmed watched IDs")
        XCTAssertEqual(svc.overlayLiveUserData(on: ep).resumeSeconds, 0, accuracy: 0.1, "Confirmed season must supersede older snapshot")
    }

    func testHealth136ResumeFailureRetainsLastGoodRowsAndUpdatesNextUp() async throws {
        let svc = try seedActiveService()
        let movie = try decodeItem(#"{"Id":"m1","Type":"Movie","Name":"In progress","RunTimeTicks":18000000000}"#)
        svc.recordLocalPlaybackProgress(item: movie, seconds: 240, knownDuration: 1800)
        XCTAssertEqual(svc.resumeItems.map(\.Id), ["m1"])
        OrderedMockURLProtocol.reset { req in
            let next = req.url!.path.hasSuffix("/Shows/NextUp")
            let json = #"{"Items":[{"Id":"e2","Type":"Episode","Name":"Next"}],"TotalRecordCount":1}"#
            return (HTTPURLResponse(url: req.url!, statusCode: next ? 200 : 503, httpVersion: nil, headerFields: nil)!, next ? Data(json.utf8) : Data())
        }
        await svc.refreshContinueWatchingAfterPlayback()
        XCTAssertEqual(svc.nextUpItems.map(\.Id), ["e2"])
        XCTAssertEqual(svc.resumeItems.map(\.Id), ["m1"], "Resume 503 must not discard a fresh local row")
    }

    func testHealth136FavoriteServerFailureKeepsLastSuccessfulCache() async throws {
        let svc = try seedActiveService()
        OrderedMockURLProtocol.reset { req in
            let json = #"{"Items":[{"Id":"fav1","Name":"F","Type":"Movie","UserData":{"IsFavorite":true}}],"TotalRecordCount":1}"#
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        _ = await svc.fetchAllFavorites()
        XCTAssertEqual(svc.cachedFavoriteItems.map(\.Id), ["fav1"])
        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
        }
        _ = await svc.fetchAllFavorites()
        XCTAssertEqual(svc.cachedFavoriteItems.map(\.Id), ["fav1"], "503 is not a valid empty library")
    }

    func testHealth136FavoriteAt301IncludedByWatchedFilter() async throws {
        let svc = try seedActiveService()
        OrderedMockURLProtocol.reset { req in
            let query = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let start = Int(query.first { $0.name == "StartIndex" }?.value ?? "0") ?? 0
            let limit = Int(query.first { $0.name == "Limit" }?.value ?? "301") ?? 301
            let filter = query.first { $0.name == "Filters" }?.value ?? ""
            let onlyUnplayed = filter.contains("IsUnplayed") || query.contains { $0.name == "IsPlayed" && $0.value == "false" }
            let ids = onlyUnplayed ? [301] : Array(1...301)
            let entries: [[String: Any]] = ids.dropFirst(start).prefix(limit).map { i in
                ["Id": String(i), "Name": "Favorite", "Type": "Movie", "UserData": ["Played": i < 301, "IsFavorite": true]]
            }
            let payload = (try? JSONSerialization.data(withJSONObject: ["Items": entries, "TotalRecordCount": ids.count])) ?? Data()
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
        }
        let found = await svc.fetchAllFavorites(watchedFilter: false)
        XCTAssertEqual(found.map(\.Id), ["301"], "Only unplayed favorite is beyond first 300")
    }

    func testHealth136SuccessfulEmptyClearsBothRailsAndFavorites() async throws {
        let svc = try seedActiveService()
        let item = try decodeItem(#"{"Id":"old","Name":"Old","Type":"Movie"}"#)
        svc.resumeItems = [item]
        svc.nextUpItems = [item]
        svc.cachedFavoriteItems = [item]
        OrderedMockURLProtocol.reset { req in
            let json = #"{"Items":[],"TotalRecordCount":0}"#
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        await svc.refreshContinueWatchingAfterPlayback()
        _ = await svc.fetchAllFavorites()
        XCTAssertTrue(svc.resumeItems.isEmpty && svc.nextUpItems.isEmpty && svc.cachedFavoriteItems.isEmpty)
    }

    // MARK: - v1.4.0 Track A/C/D Integration Regressions

    func testHealth140CrossFilterLibraryFailureClearsStaleRows() throws {
        var state = LibraryQueryPaginationState<EmbyItem>()
        let itemA = try decodeItem(#"{"Id":"a1","Name":"Alpha","Type":"Movie"}"#)
        let genA = state.beginFirstPage(queryKey: "lib|all")
        XCTAssertTrue(state.finishFirstPage(generation: genA, queryKey: "lib|all", items: [itemA], total: 1, didSucceed: true))
        XCTAssertEqual(state.items.map(\.Id), ["a1"])

        // Same-query retry failure retains existing rows with inline error.
        let genRetry = state.beginFirstPage(queryKey: "lib|all")
        XCTAssertEqual(state.items.map(\.Id), ["a1"])
        XCTAssertTrue(state.finishFirstPage(generation: genRetry, queryKey: "lib|all", items: [], total: 0, didSucceed: false))
        XCTAssertEqual(state.items.map(\.Id), ["a1"])
        XCTAssertNotNil(state.loadError)

        // Switching filter immediately clears stale rows so failed filter B never shows filter A items.
        let genB = state.beginFirstPage(queryKey: "lib|unwatched")
        XCTAssertTrue(state.items.isEmpty)
        XCTAssertEqual(state.totalCount, 0)
        XCTAssertTrue(state.finishFirstPage(generation: genB, queryKey: "lib|unwatched", items: [], total: 0, didSucceed: false))
        XCTAssertTrue(state.items.isEmpty)
        XCTAssertNotNil(state.loadError)
    }

    func testHealth140ResumeSuccessAndNextUpFailureKeepsNextUp() async throws {
        let svc = try seedActiveService()
        let next1 = try decodeItem(#"{"Id":"e1","Type":"Episode","Name":"KeepMe"}"#)
        svc.nextUpItems = [next1]
        OrderedMockURLProtocol.reset { req in
            let isNext = req.url!.path.hasSuffix("/Shows/NextUp")
            if isNext {
                return (HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
            }
            let json = #"{"Items":[{"Id":"m2","Type":"Movie","Name":"FreshResume"}],"TotalRecordCount":1}"#
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        await svc.refreshContinueWatchingAfterPlayback()
        XCTAssertEqual(svc.resumeItems.map(\.Id), ["m2"])
        XCTAssertEqual(svc.nextUpItems.map(\.Id), ["e1"])
    }

    func testHealth140FavoritesPaginationFailurePreservesPriorCache() async throws {
        let svc = try seedActiveService()
        let prior = try decodeItem(#"{"Id":"fav-old","Name":"OldFav","Type":"Movie","UserData":{"IsFavorite":true}}"#)
        svc.cachedFavoriteItems = [prior]
        OrderedMockURLProtocol.reset { req in
            let query = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let start = Int(query.first { $0.name == "StartIndex" }?.value ?? "0") ?? 0
            if start >= 300 {
                return (HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
            }
            let entries: [[String: Any]] = (1...300).map { i in
                ["Id": "p\(i)", "Name": "Item \(i)", "Type": "Movie", "UserData": ["IsFavorite": true]]
            }
            let payload = (try? JSONSerialization.data(withJSONObject: ["Items": entries, "TotalRecordCount": 450])) ?? Data()
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
        }
        let res = await svc.fetchAllFavoritesResult()
        XCTAssertFalse(res.didSucceed)
        XCTAssertEqual(svc.cachedFavoriteItems.map(\.Id), ["fav-old"])
        XCTAssertEqual(res.items.map(\.Id), ["fav-old"])
    }

    func testHealth140PlaybackSessionCoordinatorStopsOldSessionEvenWhenCancelled() async throws {
        let svc = try seedActiveService()
        let stopExpectation = expectation(description: "Stopped received")
        OrderedMockURLProtocol.reset { req in
            if req.url?.path.hasSuffix("/Sessions/Playing/Stopped") == true {
                stopExpectation.fulfill()
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        let stamp = svc.currentStamp()
        let sent = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await PlaybackSessionCoordinator.dispatchUncancellableStop(
                emby: svc,
                itemId: "movie-1",
                mediaSourceId: "src-a",
                playSessionId: "sess-a",
                positionTicks: 120_000_000,
                stamp: stamp
            )
        }.value
        await fulfillment(of: [stopExpectation], timeout: 3)
        XCTAssertTrue(sent)
    }

    func testHealth140SubtitleSelectionPrefersMatchingExternalTrackAtNonZeroIndex() {
        let tracks = ["chi", "eng", "eng"]
        var picked: [Int] = []
        var alreadySelected = false
        for (idx, lang) in tracks.enumerated() {
            let pick = SubtitleSelectionPolicy.shouldAutoSelectExternalSubtitle(
                trackLang: lang,
                preferSubDisabled: false,
                hasSavedLocalSubtitle: false,
                preferredSubLang: "en",
                alreadySelectedExternal: alreadySelected
            )
            if pick {
                picked.append(idx)
                alreadySelected = true
            }
        }
        XCTAssertEqual(picked, [1])
    }

    func testHealth140ConfirmedUnplayedClearsStaleSnapshot() async throws {
        let svc = try seedActiveService()
        let movie = try decodeItem(#"{"Id":"m-snap","Name":"SnapMovie","Type":"Movie","RunTimeTicks":36000000000}"#)
        svc.recordLocalPlaybackProgress(item: movie, seconds: 240, knownDuration: 3600)
        XCTAssertEqual(svc.overlayLiveUserData(on: movie).resumeSeconds, 240, accuracy: 0.1)
        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        let ok = await svc.setPlayed(itemId: "m-snap", played: false)
        XCTAssertTrue(ok)
        XCTAssertNil(svc.localPlaybackSnapshots["m-snap"])
        XCTAssertFalse(svc.isEffectivelyPlayed(movie))
        XCTAssertEqual(svc.overlayLiveUserData(on: movie).resumeSeconds, 0, accuracy: 0.1)
    }
}

// Independent review of Lutra 1.4.0. All traffic goes through OrderedMockURLProtocol.
extension UnifiedRegressionTests {
    private func review140Movie() throws -> EmbyItem {
        try decodeItem(#"{"Id":"m1","Name":"Movie","Type":"Movie","RunTimeTicks":18000000000}"#)
    }

    private func awaitHomeSnapshot(at snapshotURL: URL, after date: Date) async throws -> HomeSnapshotCache {
        for _ in 0..<120 {
            try await Task.sleep(nanoseconds: 20_000_000)
            if let data = try? Data(contentsOf: snapshotURL),
               let snap = try? JSONDecoder().decode(HomeSnapshotCache.self, from: data),
               snap.savedAt > date { return snap }
        }
        throw NSError(domain: "Missing isolated home snapshot", code: 140)
    }

    private func check140Home(resume: Int, next: Int) async throws {
        let svc = try seedActiveService()
        let m = try review140Movie()
        svc.recordLocalPlaybackProgress(item: m, seconds: 240, knownDuration: 1800)
        svc.nextUpItems = [try decodeItem(#"{"Id":"ep2","Name":"Next","Type":"Episode"}"#)]
        XCTAssertEqual(svc.resumeItems.map(\.Id), ["m1"])
        let profile = try XCTUnwrap(svc.activeProfileId)
        let snapshotURL = try XCTUnwrap(svc.homeSnapshotFileURL(for: profile))
        await Task.yield()
        await svc.drainSnapshotOperationsForTesting()
        let start = Date()
        svc.persistCurrentHomeSnapshot(for: profile, delayNanoseconds: 0)
        let prior = try await awaitHomeSnapshot(at: snapshotURL, after: start)
        XCTAssertEqual(prior.resumeItems.map(\.Id), ["m1"])
        XCTAssertEqual(prior.nextUpItems.map(\.Id), ["ep2"])
        OrderedMockURLProtocol.reset { req in
            let path = req.url!.path
            let status = path.hasSuffix("/Items/Resume") ? resume : (path.hasSuffix("/Shows/NextUp") ? next : 200)
            return (HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
        }
        await svc.fetchHomeContent(force: true)
        let written = try await awaitHomeSnapshot(at: snapshotURL, after: prior.savedAt)
        XCTAssertEqual(written.resumeItems.map(\.Id), resume == 200 ? [] : ["m1"], "Resume in snapshot")
        XCTAssertEqual(written.nextUpItems.map(\.Id), next == 200 ? [] : ["ep2"], "NextUp in snapshot")
        let paths = OrderedMockURLProtocol.snapshotRecordedRequests().compactMap { $0.url?.path }
        XCTAssertTrue(paths.contains { $0.hasSuffix("/Items/Resume") })
        XCTAssertTrue(paths.contains { $0.hasSuffix("/Shows/NextUp") })
        XCTAssertEqual(svc.resumeItems.map(\.Id), resume == 200 ? [] : ["m1"])
        XCTAssertEqual(svc.nextUpItems.map(\.Id), next == 200 ? [] : ["ep2"])
    }

    func testReview140HomeResume503() async throws { try await check140Home(resume: 503, next: 200) }
    func testReview140HomeNext503() async throws { try await check140Home(resume: 200, next: 503) }
    func testReview140HomeSuccessfulEmptyControl() async throws { try await check140Home(resume: 200, next: 200) }

    func testReview140StaleFullFavoriteRead() async throws {
        let svc = try seedActiveService()
        let m = try review140Movie()
        let entered = expectation(description: "server captured empty list")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            if req.httpMethod == "GET" {
                entered.fulfill()
                if gate.wait(timeout: .now() + 6) == .timedOut { XCTFail("GET gate timed out") }
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }
        let read = Task { await svc.fetchAllFavoritesResult() }
        await fulfillment(of: [entered], timeout: 3)
        let ok = await svc.setFavorite(itemId: m.Id, favorite: true, itemSnapshot: m)
        XCTAssertTrue(ok)
        XCTAssertTrue(svc.favoriteItemIds.contains(m.Id))
        XCTAssertTrue(svc.cachedFavoriteItems.contains { $0.Id == m.Id })
        gate.signal()
        _ = await read.value
        XCTAssertTrue(svc.favoriteItemIds.contains(m.Id), "Late older GET erased acknowledged favorite")
        XCTAssertTrue(svc.cachedFavoriteItems.contains { $0.Id == m.Id }, "Late older GET erased favorite card")
    }

    func testReview140DelayedFirstFavoriteAck() async throws {
        let svc = try seedActiveService()
        let m = try review140Movie()
        let entered = expectation(description: "first POST accepted, delay response only")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            var status = 204
            if req.httpMethod == "POST" {
                if OrderedMockURLProtocol.snapshotRecordedRequests().filter({ $0.httpMethod == "POST" }).count == 1 {
                    entered.fulfill()
                    if gate.wait(timeout: .now() + 6) == .timedOut { XCTFail("POST gate timed out") }
                } else {
                    status = 500
                }
            }
            return (HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data())
        }
        let first = Task { await svc.setFavorite(itemId: m.Id, favorite: true, itemSnapshot: m) }
        await fulfillment(of: [entered], timeout: 3)
        let second = await svc.setFavorite(itemId: m.Id, favorite: false, itemSnapshot: m)
        let third = await svc.setFavorite(itemId: m.Id, favorite: true, itemSnapshot: m)
        XCTAssertTrue(second)
        XCTAssertFalse(third)
        XCTAssertFalse(svc.favoriteItemIds.contains(m.Id))
        gate.signal()
        let firstOK = await first.value
        XCTAssertTrue(firstOK)
        XCTAssertEqual(OrderedMockURLProtocol.snapshotRecordedRequests().compactMap(\.httpMethod), ["POST", "DELETE", "POST"])
        XCTAssertFalse(svc.favoriteItemIds.contains(m.Id), "Old ACK beat newer successful DELETE")
        XCTAssertFalse(svc.cachedFavoriteItems.contains { $0.Id == m.Id }, "Old ACK revived favorite card")
    }

    // Proposed product criterion. Regional variants should outrank a generic language match.
    func testReview140TraditionalPreferenceBeforeFallback() {
        var choice: String?
        for lang in ["zh-Hans", "zh-Hant"] {
            if SubtitleSelectionPolicy.shouldAutoSelectExternalSubtitle(
                trackLang: lang,
                preferSubDisabled: false,
                hasSavedLocalSubtitle: false,
                preferredSubLang: "zh-Hant",
                alreadySelectedExternal: choice != nil
            ) {
                choice = lang
            }
        }
        XCTAssertEqual(choice, "zh-Hant")
    }

    // MARK: - v1.4.1 Additional Coverage for Review Findings

    func testReview140HomeBoth503RetainsRowsAndKeepsSnapshot() async throws {
        let svc = try seedActiveService()
        let m = try review140Movie()
        svc.recordLocalPlaybackProgress(item: m, seconds: 240, knownDuration: 1800)
        svc.nextUpItems = [try decodeItem(#"{"Id":"ep2","Name":"Next","Type":"Episode"}"#)]
        let profile = try XCTUnwrap(svc.activeProfileId)
        let snapshotURL = try XCTUnwrap(svc.homeSnapshotFileURL(for: profile))
        await svc.drainSnapshotOperationsForTesting()
        let start = Date()
        svc.persistCurrentHomeSnapshot(for: profile, delayNanoseconds: 0)
        let prior = try await awaitHomeSnapshot(at: snapshotURL, after: start)

        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
        }
        await svc.fetchHomeContent(force: true)
        await svc.drainSnapshotOperationsForTesting()

        XCTAssertEqual(svc.resumeItems.map(\.Id), ["m1"])
        XCTAssertEqual(svc.nextUpItems.map(\.Id), ["ep2"])
        let persisted = try JSONDecoder().decode(HomeSnapshotCache.self, from: Data(contentsOf: snapshotURL))
        XCTAssertEqual(persisted.savedAt, prior.savedAt, "Total outage must not overwrite disk snapshot")
        XCTAssertEqual(persisted.resumeItems.map(\.Id), ["m1"])
        XCTAssertEqual(persisted.nextUpItems.map(\.Id), ["ep2"])
    }

    func testReview140HomeSlowRefreshDoesNotOverwriteNewerRefresh() async throws {
        let svc = try seedActiveService()
        let slowEntered = expectation(description: "slow refresh resume entered")
        let gate = DispatchSemaphore(value: 0)

        OrderedMockURLProtocol.reset { req in
            let path = req.url!.path
            if path.hasSuffix("/Items/Resume") {
                let callNum = OrderedMockURLProtocol.snapshotRecordedRequests().filter { $0.url?.path.hasSuffix("/Items/Resume") == true }.count
                if callNum == 1 {
                    slowEntered.fulfill()
                    _ = gate.wait(timeout: .now() + 6)
                    let oldJSON = #"{"Items":[{"Id":"old-r","Name":"Old","Type":"Movie"}],"TotalRecordCount":1}"#
                    return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(oldJSON.utf8))
                } else {
                    let newJSON = #"{"Items":[{"Id":"new-r","Name":"New","Type":"Movie"}],"TotalRecordCount":1}"#
                    return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(newJSON.utf8))
                }
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
        }

        let slowTask = Task { await svc.fetchHomeContent(force: true) }
        await fulfillment(of: [slowEntered], timeout: 3)
        await svc.fetchHomeContent(force: true)
        XCTAssertEqual(svc.resumeItems.map(\.Id), ["new-r"])

        gate.signal()
        await slowTask.value
        XCTAssertEqual(svc.resumeItems.map(\.Id), ["new-r"], "Slower older home refresh must not overwrite newer refresh")
    }

    func testReview140FavoriteEmptyWithoutConcurrentMutationStillClears() async throws {
        let svc = try seedActiveService()
        let m = try review140Movie()
        svc.favoriteItemIds = [m.Id]
        svc.cachedFavoriteItems = [m]
        OrderedMockURLProtocol.reset { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
             Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
        }
        let res = await svc.fetchAllFavoritesResult()
        XCTAssertTrue(res.didSucceed)
        XCTAssertTrue(res.items.isEmpty)
        XCTAssertTrue(svc.favoriteItemIds.isEmpty)
        XCTAssertTrue(svc.cachedFavoriteItems.isEmpty)
    }

    func testReview140FavoriteConcurrentMutationIsolatedAcrossAccountSwitch() async throws {
        let profileA = makeProfile(id: "prof-A", name: "Server A", host: "a.example.invalid", userId: "uA")
        let profileB = makeProfile(id: "prof-B", name: "Server B", host: "b.example.invalid", userId: "uB")
        sandbox.credentialStore.seedToken("tok-a", for: profileA.id)
        sandbox.credentialStore.seedToken("tok-b", for: profileB.id)
        sandbox.defaults.set(try JSONEncoder().encode([profileA, profileB]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(profileA.id, forKey: "emby_active_profile_id")
        let svc = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
        let m = try review140Movie()

        let entered = expectation(description: "account A favorite POST entered")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { req in
            if req.httpMethod == "POST" {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 6)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }

        let favTask = Task { await svc.setFavorite(itemId: m.Id, favorite: true, itemSnapshot: m) }
        await fulfillment(of: [entered], timeout: 3)

        XCTAssertTrue(svc.applyProfile(profileB, userInitiated: true))
        XCTAssertTrue(svc.favoriteItemIds.isEmpty)
        XCTAssertTrue(svc.cachedFavoriteItems.isEmpty)

        gate.signal()
        let ok = await favTask.value
        XCTAssertFalse(ok)
        XCTAssertTrue(svc.favoriteItemIds.isEmpty, "Account A late favorite ACK must not leak into Account B")
        XCTAssertTrue(svc.cachedFavoriteItems.isEmpty)
    }

    func testReview140BoxSetAndContainersAreNotDirectlyPlayable() throws {
        let movie = try decodeItem(#"{"Id":"m","Name":"Movie","Type":"Movie"}"#)
        let ep = try decodeItem(#"{"Id":"e","Name":"Ep","Type":"Episode"}"#)
        let series = try decodeItem(#"{"Id":"s","Name":"Show","Type":"Series"}"#)
        let season = try decodeItem(#"{"Id":"sn","Name":"Season 1","Type":"Season"}"#)
        let boxSet = try decodeItem(#"{"Id":"b","Name":"Trilogy","Type":"BoxSet"}"#)
        let folder = try decodeItem(#"{"Id":"f","Name":"Folder","Type":"Folder"}"#)
        let collection = try decodeItem(#"{"Id":"c","Name":"Movies","Type":"CollectionFolder"}"#)

        XCTAssertTrue(movie.isDirectlyPlayable)
        XCTAssertTrue(ep.isDirectlyPlayable)
        XCTAssertFalse(series.isDirectlyPlayable)
        XCTAssertFalse(season.isDirectlyPlayable)
        XCTAssertFalse(boxSet.isDirectlyPlayable)
        XCTAssertFalse(folder.isDirectlyPlayable)
        XCTAssertFalse(collection.isDirectlyPlayable)
    }

    func testReview140SubtitleBestIndexPrefersExactVariantAndFallsBackWhenAbsent() {
        XCTAssertEqual(
            SubtitleSelectionPolicy.bestExternalSubtitleIndex(
                trackLanguages: ["zh-Hans", "zh-Hant"],
                preferSubDisabled: false,
                hasSavedLocalSubtitle: false,
                preferredSubLang: "zh-Hant"
            ),
            1
        )
        XCTAssertEqual(
            SubtitleSelectionPolicy.bestExternalSubtitleIndex(
                trackLanguages: ["zh-Hans", "zh-TW"],
                preferSubDisabled: false,
                hasSavedLocalSubtitle: false,
                preferredSubLang: "zh-Hant"
            ),
            1
        )
        XCTAssertEqual(
            SubtitleSelectionPolicy.bestExternalSubtitleIndex(
                trackLanguages: ["en", "zh-Hans"],
                preferSubDisabled: false,
                hasSavedLocalSubtitle: false,
                preferredSubLang: "zh-Hant"
            ),
            1,
            "Falls back to Simplified Chinese when Traditional is absent"
        )
        XCTAssertNil(
            SubtitleSelectionPolicy.bestExternalSubtitleIndex(
                trackLanguages: ["zh-Hans", "zh-Hant"],
                preferSubDisabled: true,
                hasSavedLocalSubtitle: false,
                preferredSubLang: "zh-Hant"
            )
        )
    }
}
