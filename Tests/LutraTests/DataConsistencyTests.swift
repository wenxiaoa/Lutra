import Foundation
import XCTest
@testable import Lutra

@MainActor
final class DataConsistencyTests: XCTestCase {
    private var sandbox: IsolatedTestSandbox!

    override func setUpWithError() throws {
        sandbox = try IsolatedTestSandbox(name: "DataConsistency")
        OrderedMockURLProtocol.reset()
    }

    override func tearDown() {
        OrderedMockURLProtocol.reset()
        sandbox?.cleanup()
        sandbox = nil
    }

    private func makeProfile(id: String = "prof-1", host: String = "emby.local", userId: String = "user-1") -> SavedServerProfile {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = host
        comps.port = 8096
        let url = comps.string ?? ""
        return SavedServerProfile(
            id: id,
            name: "Test Server",
            primaryURL: url,
            backupURLs: [],
            activeURL: url,
            apiPrefix: "/emby",
            userId: userId,
            username: "tester",
            accessToken: "",
            lastConnectedAt: Date()
        )
    }

    private func makeURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "emby.local"
        comps.port = 8096
        comps.path = path
        if !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        return try XCTUnwrap(comps.url)
    }

    private func decodeItem(_ json: String) throws -> EmbyItem {
        try JSONDecoder().decode(EmbyItem.self, from: Data(json.utf8))
    }

    // MARK: - 1. PlayMethod Inference (DirectPlay / DirectStream / Transcode)

    func testPlayMethodInferenceDoesNotBlindlyMarkHLSAsTranscode() throws {
        // Static DirectStreamUrl -> DirectPlay
        let staticDirect = try makeURL(
            path: "/emby/Videos/100/stream.mkv",
            queryItems: [URLQueryItem(name: "static", value: "true")]
        )
        XCTAssertEqual(
            EmbyService.inferPlayMethod(fromDirectStreamURL: staticDirect, source: nil),
            .directPlay
        )

        // HLS (.m3u8) DirectStreamUrl without transcoding params -> DirectStream (NOT Transcode)
        let hlsDirect = try makeURL(
            path: "/emby/Videos/100/master.m3u8",
            queryItems: [URLQueryItem(name: "MediaSourceId", value: "ms-1")]
        )
        XCTAssertEqual(
            EmbyService.inferPlayMethod(fromDirectStreamURL: hlsDirect, source: nil),
            .directStream
        )

        // DirectStreamUrl carrying explicit transcode codec -> Transcode
        let directWithTranscodeParam = try makeURL(
            path: "/emby/Videos/100/stream.mp4",
            queryItems: [URLQueryItem(name: "VideoCodec", value: "h264")]
        )
        XCTAssertEqual(
            EmbyService.inferPlayMethod(fromDirectStreamURL: directWithTranscodeParam, source: nil),
            .transcode
        )

        // TranscodingUrl remuxing with VideoCodec=copy & AudioCodec=copy -> DirectStream
        let remuxCopy = try makeURL(
            path: "/emby/Videos/100/main.m3u8",
            queryItems: [
                URLQueryItem(name: "VideoCodec", value: "copy"),
                URLQueryItem(name: "AudioCodec", value: "copy")
            ]
        )
        XCTAssertEqual(
            EmbyService.inferPlayMethod(fromTranscodingURL: remuxCopy, source: nil),
            .directStream
        )

        // TranscodingUrl with only ContainerNotSupported reason -> DirectStream
        let containerRemux = try makeURL(
            path: "/emby/Videos/100/main.m3u8",
            queryItems: [
                URLQueryItem(name: "TranscodeReasons", value: "ContainerNotSupported")
            ]
        )
        XCTAssertEqual(
            EmbyService.inferPlayMethod(fromTranscodingURL: containerRemux, source: nil),
            .directStream
        )

        // TranscodingUrl with actual re-encode codec / bitrate -> Transcode
        let realTranscode = try makeURL(
            path: "/emby/Videos/100/main.m3u8",
            queryItems: [
                URLQueryItem(name: "VideoCodec", value: "h264"),
                URLQueryItem(name: "VideoBitrate", value: "8000000")
            ]
        )
        XCTAssertEqual(
            EmbyService.inferPlayMethod(fromTranscodingURL: realTranscode, source: nil),
            .transcode
        )
    }

    // MARK: - 2. setSeasonPlayed Partial-Success Incremental Rollback & UI Propagation

    func testSetSeasonPlayedPartialSuccessPreservesSucceededAndRollsBackOnlyFailed() async throws {
        let profile = makeProfile()
        sandbox.credentialStore.seedToken("tok-1", for: profile.id)
        sandbox.defaults.set(try JSONEncoder().encode([profile]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(profile.id, forKey: "emby_active_profile_id")

        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            if url.path.contains("/PlayedItems/season-1") {
                return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path.contains("/PlayedItems/ep-1") {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
            }
            if url.path.contains("/PlayedItems/ep-2") {
                return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }

        let svc = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
        let ep1 = try decodeItem(#"{"Id":"ep-1","Name":"Episode 1","Type":"Episode","UserData":{"Played":false}}"#)
        let ep2 = try decodeItem(#"{"Id":"ep-2","Name":"Episode 2","Type":"Episode","UserData":{"Played":false}}"#)
        svc.nextUpItems = [ep1, ep2]
        svc.playedItemIds.insert("unrelated-movie")

        let allSucceeded = await svc.setSeasonPlayed(
            seasonId: "season-1",
            episodeIds: ["ep-1", "ep-2"],
            played: true
        )

        XCTAssertFalse(allSucceeded, "Partial failure should return false")
        XCTAssertTrue(svc.playedItemIds.contains("ep-1"), "Succeeded episode ep-1 must stay played")
        XCTAssertFalse(svc.playedItemIds.contains("ep-2"), "Failed episode ep-2 must roll back to unplayed")
        XCTAssertFalse(svc.playedItemIds.contains("season-1"), "Season ID must roll back when not all episodes succeeded")
        XCTAssertTrue(svc.playedItemIds.contains("unrelated-movie"), "Unrelated played item must not be clobbered")

        let updatedEp1 = svc.nextUpItems.first(where: { $0.Id == "ep-1" })
        let updatedEp2 = svc.nextUpItems.first(where: { $0.Id == "ep-2" })
        XCTAssertEqual(updatedEp1?.UserData?.Played, true, "Succeeded episode update must propagate into loaded collections")
        XCTAssertEqual(updatedEp2?.UserData?.Played, false, "Failed episode rollback must propagate into loaded collections")
    }

    // MARK: - 3. setFavorite Incremental Rollback

    func testSetFavoriteRollbackIsIncrementalAndPreservesOtherCachedFavorites() async throws {
        let profile = makeProfile()
        sandbox.credentialStore.seedToken("tok-1", for: profile.id)
        sandbox.defaults.set(try JSONEncoder().encode([profile]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(profile.id, forKey: "emby_active_profile_id")

        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            if url.path.contains("/FavoriteItems/item-A") {
                return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }

        let svc = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
        let itemA = try decodeItem(#"{"Id":"item-A","Name":"Movie A","Type":"Movie","UserData":{"IsFavorite":false}}"#)
        let itemB = try decodeItem(#"{"Id":"item-B","Name":"Movie B","Type":"Movie","UserData":{"IsFavorite":true}}"#)
        svc.favoriteItemIds = ["item-B"]
        svc.cachedFavoriteItems = [itemB]
        svc.latestMovies = [itemA, itemB]

        let ok = await svc.setFavorite(itemId: "item-A", favorite: true, itemSnapshot: itemA)

        XCTAssertFalse(ok)
        XCTAssertFalse(svc.favoriteItemIds.contains("item-A"))
        XCTAssertTrue(svc.favoriteItemIds.contains("item-B"))
        XCTAssertEqual(svc.cachedFavoriteItems.map(\.Id), ["item-B"], "Rolling back item-A must not clobber item-B")
        XCTAssertEqual(
            svc.latestMovies.first(where: { $0.Id == "item-A" })?.UserData?.IsFavorite,
            false,
            "Failed favorite rollback must clear optimistic UserData.IsFavorite in loaded collections"
        )
    }

    // MARK: - 4. HomeSnapshotStore Causal Sequence Ordering

    func testHomeSnapshotStoreRejectsStaleWriteArrivingAfterCancelAndDelete() async throws {
        let store = HomeSnapshotStore()
        let fileURL = sandbox.snapshotDir.appendingPathComponent("causal_test.json")
        let emptySnap = HomeSnapshotCache(
            libraries: [],
            resumeItems: [],
            nextUpItems: [],
            latestMovies: [],
            latestShows: [],
            sections: [],
            savedAt: Date()
        )

        // Newer cancelAndDelete (seq=2) arrives at the actor BEFORE an older scheduled write (seq=1)
        await store.cancelAndDelete(profileID: "prof-1", url: fileURL, sequence: 2)
        await store.scheduleWrite(
            profileID: "prof-1",
            url: fileURL,
            snapshot: emptySnap,
            sequence: 1,
            delayNanoseconds: 0
        )
        await store.drainAll()

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fileURL.path),
            "Out-of-order stale write (seq=1) must be rejected after cancelAndDelete (seq=2)"
        )

        // Subsequent newer write (seq=3) must succeed
        await store.writeImmediately(profileID: "prof-1", url: fileURL, snapshot: emptySnap, sequence: 3)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: fileURL.path),
            "Newer write (seq=3) after cancelAndDelete (seq=2) must succeed"
        )
    }

    // MARK: - 5. Hide-All-Libraries Immediate Clearing

    func testToggleLibraryVisibilityImmediatelyClearsLatestMoviesAndShowsWhenLastHidden() throws {
        let profile = makeProfile()
        sandbox.credentialStore.seedToken("tok-1", for: profile.id)
        sandbox.defaults.set(try JSONEncoder().encode([profile]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(profile.id, forKey: "emby_active_profile_id")

        let svc = sandbox.makeEmbyService(autoRestore: true)
        let lib1 = try decodeItem(#"{"Id":"lib-1","Name":"Movies","Type":"CollectionFolder","CollectionType":"movies"}"#)
        let movie1 = try decodeItem(#"{"Id":"m-1","Name":"Movie 1","Type":"Movie"}"#)
        let show1 = try decodeItem(#"{"Id":"s-1","Name":"Show 1","Type":"Series"}"#)

        svc.libraries = [lib1]
        svc.librarySections = [(library: lib1, items: [movie1])]
        svc.latestMovies = [movie1]
        svc.latestShows = [show1]

        svc.toggleLibraryVisibility("lib-1")

        XCTAssertTrue(svc.visibleLibraries.isEmpty)
        XCTAssertTrue(svc.librarySections.isEmpty)
        XCTAssertTrue(svc.latestMovies.isEmpty, "Hiding the last visible library must immediately clear latestMovies")
        XCTAssertTrue(svc.latestShows.isEmpty, "Hiding the last visible library must immediately clear latestShows")
    }

    // MARK: - 6. R0 Regression: Player Error Sanitization (#03)

    func testSanitizePlayerErrorMessageStripsCredentialsURLsAndPaths() throws {
        let streamURL = try makeURL(
            path: "/emby/Videos/42/stream.mkv",
            queryItems: [
                URLQueryItem(name: "api_key", value: "SECRET123"),
                URLQueryItem(name: "Static", value: "true")
            ]
        ).absoluteString
        let authURL = try makeURL(
            path: "/stream",
            queryItems: [URLQueryItem(name: "token", value: "XYZ999")]
        ).absoluteString

        let syntheticErrors = [
            "Failed to open \(streamURL) (401 Unauthorized)",
            "HTTP 403 Forbidden X-Emby-Token: TOK456 on \(authURL)",
            "Demuxer failed reading /Users/alice/Private/secret_movie.mkv: connection timed out",
            "mpv_error: unsupported codec hevc_main10 for /var/mobile/Containers/secret.mp4",
            "Metal CAMetalLayer init failed: device lost"
        ]

        for raw in syntheticErrors {
            let sanitized = EmbyService.sanitizePlayerErrorMessage(raw)
            XCTAssertFalse(sanitized.isEmpty)
            XCTAssertFalse(sanitized.contains("SECRET123"), "Sanitized message must never leak api_key")
            XCTAssertFalse(sanitized.contains("TOK456"), "Sanitized message must never leak X-Emby-Token")
            XCTAssertFalse(sanitized.contains("XYZ999"), "Sanitized message must never leak token")
            XCTAssertFalse(sanitized.contains("emby.local"), "Sanitized message must never leak host URL")
            XCTAssertFalse(sanitized.contains("/Users/alice"), "Sanitized message must never leak local paths")
            XCTAssertFalse(sanitized.contains("/var/mobile"), "Sanitized message must never leak container paths")
        }
    }

    // MARK: - 7. R0 Regression: Failed Profile Switch Preserves Session (#10)

    func testApplyProfileFailureReturnsFalseAndPreservesCurrentSession() throws {
        let prof1 = makeProfile(id: "prof-1", host: "emby1.local", userId: "user-1")
        let prof2 = makeProfile(id: "prof-2", host: "emby2.local", userId: "user-2")
        sandbox.credentialStore.seedToken("tok-1", for: prof1.id)
        // Intentionally do NOT seed token for prof-2
        sandbox.defaults.set(try JSONEncoder().encode([prof1, prof2]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(prof1.id, forKey: "emby_active_profile_id")

        let svc = sandbox.makeEmbyService(autoRestore: true)
        XCTAssertEqual(svc.activeProfileId, "prof-1")
        XCTAssertEqual(svc.accessToken, "tok-1")

        let switched = svc.applyProfile(prof2, userInitiated: true)
        XCTAssertFalse(switched, "Switching to a profile with missing Keychain token must return false")
        XCTAssertEqual(svc.activeProfileId, "prof-1", "Active profile ID must remain unchanged on failed switch")
        XCTAssertEqual(svc.accessToken, "tok-1", "Active access token must remain unchanged on failed switch")
        XCTAssertNotNil(svc.errorMessage, "Failed profile switch must surface an error message")
    }

    // MARK: - 8. R0 Regression: Out-of-Order setFavorite Failure Does Not Clobber Newer Success (#16)

    func testSetFavoriteOutOfOrderFailureDoesNotRollbackNewerSuccess() async throws {
        let profile = makeProfile()
        sandbox.credentialStore.seedToken("tok-1", for: profile.id)
        sandbox.defaults.set(try JSONEncoder().encode([profile]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(profile.id, forKey: "emby_active_profile_id")

        final class LockedCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
        }

        let firstRequestEntered = expectation(description: "First POST favorite entered")
        let releaseFirstRequest = DispatchSemaphore(value: 0)
        let callCounter = LockedCounter()

        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            if url.path.contains("/FavoriteItems/item-A") {
                let idx = callCounter.next()

                if idx == 1 {
                    firstRequestEntered.fulfill()
                    _ = releaseFirstRequest.wait(timeout: .now() + 5)
                    return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
                }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }

        let svc = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
        let itemA = try decodeItem(#"{"Id":"item-A","Name":"Movie A","Type":"Movie","UserData":{"IsFavorite":false}}"#)
        svc.latestMovies = [itemA]

        // 1. Start first toggle (true) — blocks on network and will eventually fail with 500
        let task1 = Task { await svc.setFavorite(itemId: "item-A", favorite: true, itemSnapshot: itemA) }
        await fulfillment(of: [firstRequestEntered], timeout: 3.0)

        // 2. User immediately toggles off (false) and back on (true), both succeed
        let ok2 = await svc.setFavorite(itemId: "item-A", favorite: false, itemSnapshot: itemA)
        let ok3 = await svc.setFavorite(itemId: "item-A", favorite: true, itemSnapshot: itemA)
        XCTAssertTrue(ok2)
        XCTAssertTrue(ok3)

        // 3. Release first request to fail late
        releaseFirstRequest.signal()
        let ok1 = await task1.value
        XCTAssertFalse(ok1)

        // Final state must still reflect the newer successful toggle (true)
        XCTAssertTrue(
            svc.favoriteItemIds.contains("item-A"),
            "Late-failing older setFavorite request must not roll back a newer successful toggle"
        )
        XCTAssertEqual(
            svc.latestMovies.first(where: { $0.Id == "item-A" })?.UserData?.IsFavorite,
            true
        )
    }

    // MARK: - 9. R1 Regression: SessionStamp Guard on Playback Reporting & Local Progress (#09)

    func testStaleSessionStampDiscardsPlaybackReportingAndLocalSync() async throws {
        final class RecordedPaths: @unchecked Sendable {
            private let lock = NSLock()
            private var paths: [String] = []
            func append(_ path: String) {
                lock.lock()
                defer { lock.unlock() }
                paths.append(path)
            }
            func snapshot() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return paths
            }
        }

        let prof1 = makeProfile(id: "prof-1", host: "emby1.local", userId: "user-1")
        let prof2 = makeProfile(id: "prof-2", host: "emby2.local", userId: "user-2")
        sandbox.credentialStore.seedToken("tok-1", for: prof1.id)
        sandbox.credentialStore.seedToken("tok-2", for: prof2.id)
        sandbox.defaults.set(try JSONEncoder().encode([prof1, prof2]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(prof1.id, forKey: "emby_active_profile_id")

        let recorded = RecordedPaths()
        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            recorded.append(url.path)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }

        let svc = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
        let staleStamp = svc.currentStamp()
        let movie1 = try decodeItem(#"{"Id":"movie-1","Name":"Movie 1","Type":"Movie","RunTimeTicks":36000000000}"#)

        // Switch to prof-2 so staleStamp belongs to the old account/session
        XCTAssertTrue(svc.applyProfile(prof2, userInitiated: true))

        svc.recordLocalPlaybackProgress(item: movie1, seconds: 600, knownDuration: 3600, stamp: staleStamp)
        await svc.reportPlaybackStart(itemId: movie1.Id, mediaSourceId: "ms-1", playSessionId: "ps-1", positionTicks: 6_000_000_000, stamp: staleStamp)
        await svc.reportPlaybackProgress(itemId: movie1.Id, mediaSourceId: "ms-1", playSessionId: "ps-1", positionTicks: 6_500_000_000, isPaused: false, stamp: staleStamp)
        await svc.reportPlaybackStopped(itemId: movie1.Id, mediaSourceId: "ms-1", playSessionId: "ps-1", positionTicks: 7_000_000_000, stamp: staleStamp)

        XCTAssertTrue(svc.resumeItems.isEmpty, "Stale local progress must not pollute the new profile's resumeItems")
        XCTAssertNil(svc.localPlaybackSnapshots[movie1.Id], "Stale local progress must not pollute localPlaybackSnapshots")
        XCTAssertTrue(
            recorded.snapshot().filter { $0.contains("/Sessions/Playing") }.isEmpty,
            "Stale playback start/progress/stopped requests must be dropped before network dispatch"
        )
    }

    // MARK: - 10. R1 Regression: Background Pause Preserves Session & Reports Paused Progress (#07)

    func testHandleAppBackgroundPausePreservesSessionAndReportsPausedProgress() async throws {
        final class RecordedRequests: @unchecked Sendable {
            private let lock = NSLock()
            private var entries: [(path: String, body: String)] = []
            func append(path: String, body: String) {
                lock.lock()
                defer { lock.unlock() }
                entries.append((path, body))
            }
            func snapshot() -> [(path: String, body: String)] {
                lock.lock()
                defer { lock.unlock() }
                return entries
            }
        }

        let profile = makeProfile()
        sandbox.credentialStore.seedToken("tok-1", for: profile.id)
        sandbox.defaults.set(try JSONEncoder().encode([profile]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(profile.id, forKey: "emby_active_profile_id")

        let recorded = RecordedRequests()
        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            let bodyStr = req.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            recorded.append(path: url.path, body: bodyStr)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }

        let svc = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
        let item = try decodeItem(#"{"Id":"ep-9","Name":"Ep 9","Type":"Episode","RunTimeTicks":24000000000}"#)
        let stamp = svc.currentStamp()
        var didPause = false
        var didShutdown = false

        svc.activeSessionHook = EmbyService.ActivePlaybackSessionHook(
            item: item,
            mediaSourceId: "ms-9",
            playSessionId: "ps-9",
            stamp: stamp,
            playMethod: .directPlay,
            hasReportedStart: { true },
            currentPositionProvider: { (320, 2400) },
            pauseForBackground: { didPause = true },
            engineShutdown: { didShutdown = true }
        )

        await svc.handleAppBackgroundPause()

        XCTAssertTrue(didPause, "Background pause must pause the active player")
        XCTAssertFalse(didShutdown, "Background pause must NOT tear down or destroy the player engine")
        XCTAssertNotNil(svc.activeSessionHook, "Background pause must keep activeSessionHook intact for foreground resume")
        XCTAssertEqual(svc.localPlaybackSnapshots[item.Id]?.seconds ?? 0, 320, accuracy: 0.5)

        let requests = recorded.snapshot()
        XCTAssertTrue(
            requests.contains(where: { $0.path.contains("/Sessions/Playing/Progress") }),
            "Background pause must report paused progress"
        )
        XCTAssertFalse(
            requests.contains(where: { $0.path.contains("/Sessions/Playing/Stopped") }),
            "Background pause must NOT send Stopped"
        )
    }
}

extension DataConsistencyTests {
    func testAuditNewProgressSurvivesRejectedPlayed() async throws {
        let profile = makeProfile()
        sandbox.credentialStore.seedToken("synthetic", for: profile.id)
        sandbox.defaults.set(try JSONEncoder().encode([profile]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(profile.id, forKey: "emby_active_profile_id")
        let entered = expectation(description: "Played request in flight")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { request in
            if request.url!.path.contains("/PlayedItems/movie") {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
        }
        let service = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
        let item = try decodeItem(#"{"Id":"movie","Name":"Test","Type":"Movie","RunTimeTicks":60000000000}"#)
        service.recordLocalPlaybackProgress(item: item, seconds: 120, knownDuration: 6000)
        let action = Task { await service.setPlayed(itemId: item.Id, played: true) }
        await fulfillment(of: [entered], timeout: 3)
        service.recordLocalPlaybackProgress(item: item, seconds: 240, knownDuration: 6000)
        gate.signal()
        let accepted = await action.value
        XCTAssertFalse(accepted)
        XCTAssertEqual(service.localPlaybackSnapshots[item.Id]?.seconds, 240, "Do not overwrite newer progress")
        XCTAssertEqual(service.resumeItems.filter { $0.Id == item.Id }.count, 1, "Only one resume card per movie")
    }
}
