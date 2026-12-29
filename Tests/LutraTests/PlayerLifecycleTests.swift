import XCTest
@testable import Lutra

@MainActor
final class PlayerLifecycleTests: XCTestCase {
    func testTeardownIsIdempotentAndResetsOnNewSession() {
        let lifecycle = PlayerSessionLifecycle()

        let gen1 = lifecycle.beginSession()
        XCTAssertTrue(lifecycle.isCurrent(gen1))
        XCTAssertFalse(lifecycle.didTeardownSession)

        // First teardown succeeds and invalidates gen1
        XCTAssertTrue(lifecycle.markTeardownIfNeeded())
        XCTAssertTrue(lifecycle.didTeardownSession)
        XCTAssertFalse(lifecycle.isCurrent(gen1))

        // Duplicate teardown (e.g. close button followed by onDisappear) is a no-op
        XCTAssertFalse(lifecycle.markTeardownIfNeeded())

        // Starting a new session (episode switch or engine switch) must reset didTeardownSession
        let gen2 = lifecycle.beginSession()
        XCTAssertNotEqual(gen1, gen2)
        XCTAssertFalse(lifecycle.didTeardownSession)
        XCTAssertFalse(lifecycle.isCurrent(gen1))
        XCTAssertTrue(lifecycle.isCurrent(gen2))

        // New session can tear down cleanly once
        XCTAssertTrue(lifecycle.markTeardownIfNeeded())
        XCTAssertFalse(lifecycle.markTeardownIfNeeded())
    }

    func testBeginSessionInvalidatesPreviousGenerationAndResetsReportedStart() {
        let lifecycle = PlayerSessionLifecycle()

        let gen1 = lifecycle.beginSession()
        lifecycle.hasReportedStart = true
        XCTAssertTrue(lifecycle.consumeReportedStart())
        XCTAssertFalse(lifecycle.consumeReportedStart())

        lifecycle.hasReportedStart = true
        let gen2 = lifecycle.beginSession()
        XCTAssertFalse(lifecycle.isCurrent(gen1))
        XCTAssertTrue(lifecycle.isCurrent(gen2))
        XCTAssertFalse(lifecycle.hasReportedStart)
        XCTAssertFalse(lifecycle.consumeReportedStart())
    }

    func testResolvedEngineSwitchPositionPreservesLivePlaybackTimestamp() {
        // Live position > 1s always wins over fallback/startFromBeginning
        XCTAssertEqual(
            PlayerSessionLifecycle.resolvedEngineSwitchPosition(
                capturedCurrentPosition: 142.5,
                fallbackResumeSeconds: 30,
                startFromBeginning: true
            ),
            142.5
        )

        // Live position <= 1s falls back to resumeSeconds when not starting from beginning
        XCTAssertEqual(
            PlayerSessionLifecycle.resolvedEngineSwitchPosition(
                capturedCurrentPosition: 0.4,
                fallbackResumeSeconds: 88.0,
                startFromBeginning: false
            ),
            88.0
        )

        // Live position <= 1s with startFromBeginning returns 0
        XCTAssertEqual(
            PlayerSessionLifecycle.resolvedEngineSwitchPosition(
                capturedCurrentPosition: 0.0,
                fallbackResumeSeconds: 88.0,
                startFromBeginning: true
            ),
            0.0
        )

        // Non-finite or negative values clamp safely to 0
        XCTAssertEqual(
            PlayerSessionLifecycle.resolvedEngineSwitchPosition(
                capturedCurrentPosition: .nan,
                fallbackResumeSeconds: -12,
                startFromBeginning: false
            ),
            0.0
        )
        XCTAssertEqual(
            PlayerSessionLifecycle.resolvedEngineSwitchPosition(
                capturedCurrentPosition: .infinity,
                fallbackResumeSeconds: .nan,
                startFromBeginning: false
            ),
            0.0
        )
    }

    func testShouldUseCustomNowPlayingMatrix() {
        XCTAssertFalse(PlayerSessionLifecycle.shouldUseCustomNowPlaying(isTVOS: true, isNativeAVKit: true))
        XCTAssertTrue(PlayerSessionLifecycle.shouldUseCustomNowPlaying(isTVOS: true, isNativeAVKit: false))
        XCTAssertTrue(PlayerSessionLifecycle.shouldUseCustomNowPlaying(isTVOS: false, isNativeAVKit: true))
        XCTAssertTrue(PlayerSessionLifecycle.shouldUseCustomNowPlaying(isTVOS: false, isNativeAVKit: false))
    }

    func testNowPlayingDeactivateClearsActiveState() {
        NowPlayingManager.shared.deactivate()
        XCTAssertFalse(NowPlayingManager.shared.isActive)
        // Idempotent second call
        NowPlayingManager.shared.deactivate()
        XCTAssertFalse(NowPlayingManager.shared.isActive)
    }

    // MARK: - R1 Invariants (#04, #05, #06, #09, #20)

    private func decodeItem(_ json: String) throws -> EmbyItem {
        try JSONDecoder().decode(EmbyItem.self, from: Data(json.utf8))
    }

    func testDefaultSeekStepIsTenSeconds() {
        XCTAssertEqual(PlayerSessionLifecycle.defaultSeekStepSeconds, 10)
    }

    func testBeginSessionCapturesSessionStamp() {
        let lifecycle = PlayerSessionLifecycle()
        let stamp1 = SessionStamp(profileID: "p1", epoch: 3)
        let gen1 = lifecycle.beginSession(stamp: stamp1)
        XCTAssertTrue(lifecycle.isCurrent(gen1))
        XCTAssertEqual(lifecycle.sessionStamp, stamp1)

        let stamp2 = SessionStamp(profileID: "p2", epoch: 4)
        let gen2 = lifecycle.beginSession(stamp: stamp2)
        XCTAssertFalse(lifecycle.isCurrent(gen1))
        XCTAssertTrue(lifecycle.isCurrent(gen2))
        XCTAssertEqual(lifecycle.sessionStamp, stamp2)
    }

    func testScrubPreviewStateCommitAndCancel() {
        var scrub = ScrubPreviewState()
        XCTAssertFalse(scrub.isActive)
        XCTAssertNil(scrub.baseTime)
        XCTAssertNil(scrub.previewTime)

        scrub.begin(at: 120)
        XCTAssertTrue(scrub.isActive)
        XCTAssertEqual(scrub.baseTime, 120)
        XCTAssertEqual(scrub.previewTime, 120)

        scrub.update(deltaSeconds: 30, duration: 600)
        XCTAssertEqual(scrub.previewTime, 150)

        // Updating clamps to [0, duration]
        scrub.update(deltaSeconds: 999, duration: 600)
        XCTAssertEqual(scrub.previewTime, 600)
        scrub.update(deltaSeconds: -999, duration: 600)
        XCTAssertEqual(scrub.previewTime, 0)

        // Cancel returns original baseTime and resets active state (tvOS Back/Menu behavior)
        let cancelledBase = scrub.cancel()
        XCTAssertEqual(cancelledBase, 120)
        XCTAssertFalse(scrub.isActive)
        XCTAssertNil(scrub.baseTime)
        XCTAssertNil(scrub.previewTime)
        XCTAssertNil(scrub.cancel(), "Second cancel when inactive is a no-op")

        // Commit returns target previewTime and resets active state
        scrub.begin(at: 120)
        scrub.update(deltaSeconds: 125, duration: 600)
        let committed = scrub.commit()
        XCTAssertEqual(committed, 245)
        XCTAssertFalse(scrub.isActive)
        XCTAssertNil(scrub.baseTime)
        XCTAssertNil(scrub.previewTime)
    }

    func testPreferredSeasonIdSkipsSeasonZeroUnlessOnlySpecialsExist() throws {
        let s0 = try decodeItem(#"{"Id":"s0","Name":"Specials","Type":"Season","IndexNumber":0}"#)
        let s1 = try decodeItem(#"{"Id":"s1","Name":"Season 1","Type":"Season","IndexNumber":1}"#)
        let s2 = try decodeItem(#"{"Id":"s2","Name":"Season 2","Type":"Season","IndexNumber":2}"#)

        // Default skips Season 0 and picks Season 1
        XCTAssertEqual(
            PlayerSessionLifecycle.preferredSeasonId(in: [s0, s1, s2], seriesId: "ser-1"),
            "s1"
        )

        // When only Specials exist, falls back to Season 0
        XCTAssertEqual(
            PlayerSessionLifecycle.preferredSeasonId(in: [s0], seriesId: "ser-1"),
            "s0"
        )

        // Active resume episode in Season 2 takes precedence over Season 1
        let resumeEp = try decodeItem(#"{"Id":"ep-2-3","Name":"E3","Type":"Episode","SeriesId":"ser-1","SeasonId":"s2","ParentIndexNumber":2,"IndexNumber":3}"#)
        XCTAssertEqual(
            PlayerSessionLifecycle.preferredSeasonId(
                in: [s0, s1, s2],
                seriesId: "ser-1",
                resumeItems: [resumeEp]
            ),
            "s2"
        )

        // Explicit season ID overrides everything
        XCTAssertEqual(
            PlayerSessionLifecycle.preferredSeasonId(
                in: [s0, s1, s2],
                seriesId: "ser-1",
                resumeItems: [resumeEp],
                explicitSeasonId: "s0"
            ),
            "s0"
        )
    }

    func testSortedDeduplicatedEpisodesAndNextEpisodeAcrossSkipsAndCrossSeason() throws {
        let s1e1 = try decodeItem(#"{"Id":"e1","Name":"S1E1","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1}"#)
        let s1e1Alt = try decodeItem(#"{"Id":"e1-4k","Name":"S1E1 4K","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1}"#)
        let s1e3 = try decodeItem(#"{"Id":"e3","Name":"S1E3","Type":"Episode","ParentIndexNumber":1,"IndexNumber":3}"#)
        let s1e3Dup = try decodeItem(#"{"Id":"e3","Name":"S1E3 Dup","Type":"Episode","ParentIndexNumber":1,"IndexNumber":3}"#)
        let s2e1 = try decodeItem(#"{"Id":"e4","Name":"S2E1","Type":"Episode","ParentIndexNumber":2,"IndexNumber":1}"#)
        let s0e1 = try decodeItem(#"{"Id":"sp1","Name":"Special 1","Type":"Episode","ParentIndexNumber":0,"IndexNumber":1}"#)
        let s0e2 = try decodeItem(#"{"Id":"sp2","Name":"Special 2","Type":"Episode","ParentIndexNumber":0,"IndexNumber":2}"#)

        let sorted = PlayerSessionLifecycle.sortedDeduplicatedEpisodes([s2e1, s1e3, s0e1, s0e2, s1e1, s1e1Alt, s1e3Dup])
        XCTAssertEqual(sorted.map(\.Id), ["sp1", "sp2", "e1", "e1-4k", "e3", "e4"])

        // Season 0 advances within Season 0, but NEVER implicitly jumps from Season 0 into Season 1
        XCTAssertEqual(PlayerSessionLifecycle.nextEpisode(after: s0e1, in: sorted)?.Id, "sp2")
        XCTAssertNil(PlayerSessionLifecycle.nextEpisode(after: s0e2, in: sorted))

        // Unmerged multi-version episode with same (Season, Episode) is skipped (e1 -> e3, NOT e1-4k)
        XCTAssertEqual(PlayerSessionLifecycle.nextEpisode(after: s1e1, in: sorted)?.Id, "e3")
        XCTAssertEqual(PlayerSessionLifecycle.nextEpisode(after: s1e1Alt, in: sorted)?.Id, "e3")

        // Cross-season transition (S1E3 -> S2E1)
        XCTAssertEqual(PlayerSessionLifecycle.nextEpisode(after: s1e3, in: sorted)?.Id, "e4")
        // Finale has no next episode
        XCTAssertNil(PlayerSessionLifecycle.nextEpisode(after: s2e1, in: sorted))
    }

    func testBeginTransitionInvalidatedByTeardownAndNewTransition() {
        let lifecycle = PlayerSessionLifecycle()
        let stamp = SessionStamp(profileID: "p1", epoch: 1)
        let startGen = lifecycle.beginSession(stamp: stamp)
        XCTAssertTrue(lifecycle.isCurrent(startGen))

        guard let trans1 = lifecycle.beginTransition() else {
            return XCTFail("Expected transition generation before teardown")
        }
        XCTAssertFalse(lifecycle.isCurrent(startGen))
        XCTAssertTrue(lifecycle.isCurrent(trans1))

        guard let trans2 = lifecycle.beginTransition() else {
            return XCTFail("Expected second transition generation before teardown")
        }
        XCTAssertFalse(lifecycle.isCurrent(trans1))
        XCTAssertTrue(lifecycle.isCurrent(trans2))

        XCTAssertTrue(lifecycle.markTeardownIfNeeded())
        XCTAssertFalse(lifecycle.isCurrent(trans2))
        XCTAssertNil(lifecycle.beginTransition(), "Cannot begin transition after teardown")
    }

    func testInFlightStartIsEligibleForStopExactlyOnce() {
        let lifecycle = PlayerSessionLifecycle()
        _ = lifecycle.beginSession()
        XCTAssertFalse(lifecycle.consumeStopEligibility())

        lifecycle.markStartInFlight()
        XCTAssertTrue(lifecycle.startPendingOrSent)
        XCTAssertFalse(lifecycle.hasReportedStart)
        XCTAssertTrue(lifecycle.consumeStopEligibility())
        XCTAssertFalse(lifecycle.consumeStopEligibility())

        lifecycle.markStartConfirmed()
        XCTAssertTrue(lifecycle.hasReportedStart)
        XCTAssertTrue(lifecycle.consumeStopEligibility())
        XCTAssertFalse(lifecycle.hasReportedStart)
        XCTAssertFalse(lifecycle.startPendingOrSent)
    }

    func testPreResolvedCacheRequiresMatchingAccountEngineSourceAndAge() {
        let stampA = SessionStamp(profileID: "a", epoch: 1)
        let stampB = SessionStamp(profileID: "b", epoch: 1)
        let now = Date()
        let key = PreResolvedStreamCacheKey(
            itemId: "ep-2",
            mediaSourceId: "ms-hdr",
            stamp: stampA,
            useUniversalEngine: true
        )

        XCTAssertTrue(PlayerSessionLifecycle.canUsePreResolvedCache(
            cachedKey: key, cachedAt: now.addingTimeInterval(-20), now: now,
            targetItemId: "ep-2", preferredMediaSourceId: "ms-hdr", stamp: stampA, useUniversalEngine: true
        ))
        XCTAssertFalse(PlayerSessionLifecycle.canUsePreResolvedCache(
            cachedKey: key, cachedAt: now.addingTimeInterval(-20), now: now,
            targetItemId: "ep-2", preferredMediaSourceId: "ms-hdr", stamp: stampB, useUniversalEngine: true
        ))
        XCTAssertFalse(PlayerSessionLifecycle.canUsePreResolvedCache(
            cachedKey: key, cachedAt: now.addingTimeInterval(-20), now: now,
            targetItemId: "ep-2", preferredMediaSourceId: "ms-hdr", stamp: stampA, useUniversalEngine: false
        ))
        XCTAssertFalse(PlayerSessionLifecycle.canUsePreResolvedCache(
            cachedKey: key, cachedAt: now.addingTimeInterval(-20), now: now,
            targetItemId: "ep-2", preferredMediaSourceId: "ms-sdr", stamp: stampA, useUniversalEngine: true
        ))
        XCTAssertFalse(PlayerSessionLifecycle.canUsePreResolvedCache(
            cachedKey: key, cachedAt: now.addingTimeInterval(-95), now: now,
            targetItemId: "ep-2", preferredMediaSourceId: "ms-hdr", stamp: stampA, useUniversalEngine: true
        ))
    }
}
