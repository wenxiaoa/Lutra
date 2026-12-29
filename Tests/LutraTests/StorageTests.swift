import Foundation
import XCTest
@testable import Lutra

@MainActor
final class StorageTests: XCTestCase {
    private var sandbox: IsolatedTestSandbox!

    override func setUpWithError() throws {
        sandbox = try IsolatedTestSandbox(name: "Storage")
    }

    override func tearDown() {
        sandbox?.cleanup()
        sandbox = nil
    }

    func testSubtitlesAndSeriesMemoryAreIsolatedAcrossProfilesWithSameItemAndSeriesID() throws {
        let subService = OnlineSubtitleService(
            rootDirectory: sandbox.subtitleDir,
            tempUTF8RootDirectory: sandbox.subtitleTempDir,
            credentialStore: sandbox.credentialStore,
            proxy: nil
        )
        let memory = SeriesPlaybackMemoryStore(defaults: sandbox.defaults)

        let sharedItemId = "same-item-100"
        let sharedSeriesId = "same-series-200"

        let candA = OnlineSubtitleCandidate(
            id: "sub-A",
            title: "ServerA_Subtitle",
            providerBadge: "云端匹配",
            languageBadge: "简体",
            langCode: "chi",
            formatExt: "srt",
            durationSeconds: 3600,
            isDurationMatch: true,
            isSuspectedFragment: false,
            relevanceScore: 100,
            delivery: .directURL("http://example.invalid/a.srt")
        )
        let candB = OnlineSubtitleCandidate(
            id: "sub-B",
            title: "ServerB_Subtitle",
            providerBadge: "云端匹配",
            languageBadge: "英文",
            langCode: "eng",
            formatExt: "srt",
            durationSeconds: 3600,
            isDurationMatch: true,
            isSuspectedFragment: false,
            relevanceScore: 100,
            delivery: .directURL("http://example.invalid/b.srt")
        )

        let srtA = Data("1\n00:00:01,000 --> 00:00:03,000\nHello from A\n".utf8)
        let srtB = Data("1\n00:00:01,000 --> 00:00:03,000\nHello from B\n".utf8)

        let savedA = try subService.persistSubtitleBytes(srtA, ext: "srt", candidate: candA, itemId: sharedItemId, profileID: "profile-A")
        let savedB = try subService.persistSubtitleBytes(srtB, ext: "srt", candidate: candB, itemId: sharedItemId, profileID: "profile-B")

        XCTAssertNotEqual(savedA.localURL, savedB.localURL)
        XCTAssertEqual(subService.savedSubtitles(for: sharedItemId, profileID: "profile-A").map(\.id), ["sub-A"])
        XCTAssertEqual(subService.savedSubtitles(for: sharedItemId, profileID: "profile-B").map(\.id), ["sub-B"])
        XCTAssertTrue(subService.savedSubtitles(for: sharedItemId, profileID: nil).isEmpty)

        // Series memory isolation
        memory.update(for: sharedSeriesId, profileID: "profile-A") {
            $0.preferredSpeed = 1.5
            $0.preferredSubLang = "chi"
        }
        memory.update(for: sharedSeriesId, profileID: "profile-B") {
            $0.preferredSpeed = 2.0
            $0.preferredSubLang = "eng"
        }

        XCTAssertEqual(memory.profile(for: sharedSeriesId, profileID: "profile-A")?.preferredSpeed, 1.5)
        XCTAssertEqual(memory.profile(for: sharedSeriesId, profileID: "profile-A")?.preferredSubLang, "chi")
        XCTAssertEqual(memory.profile(for: sharedSeriesId, profileID: "profile-B")?.preferredSpeed, 2.0)
        XCTAssertEqual(memory.profile(for: sharedSeriesId, profileID: "profile-B")?.preferredSubLang, "eng")
        XCTAssertNil(memory.profile(for: sharedSeriesId, profileID: nil))

        // Temp UTF-8 normalized local subtitle isolation
        let gbFile = sandbox.rootDir.appendingPathComponent("gbk.srt")
        // Valid GB18030 bytes for "测试"
        let gbBytes = Data([0xB2, 0xE2, 0xCA, 0xD4])
        try gbBytes.write(to: gbFile)
        let normA = subService.normalizeLocalSubtitleFileToUTF8(sourceURL: gbFile, profileID: "profile-A")
        let normB = subService.normalizeLocalSubtitleFileToUTF8(sourceURL: gbFile, profileID: "profile-B")
        XCTAssertNotEqual(normA, normB, "Normalized temp subtitle files must be isolated per profile")

        // Clearing profile-A must not delete profile-B data
        subService.clearDownloadedSubtitles(forProfileID: "profile-A")
        memory.clearProfiles(forProfileID: "profile-A")
        XCTAssertTrue(subService.savedSubtitles(for: sharedItemId, profileID: "profile-A").isEmpty)
        XCTAssertEqual(subService.savedSubtitles(for: sharedItemId, profileID: "profile-B").map(\.id), ["sub-B"])
        XCTAssertNil(memory.profile(for: sharedSeriesId, profileID: "profile-A"))
        XCTAssertEqual(memory.profile(for: sharedSeriesId, profileID: "profile-B")?.preferredSpeed, 2.0)
    }

    func testUnownedLegacySubtitlesAndSeriesMemoryAreNotAutoInherited() throws {
        // Seed unowned v1 SeriesPlaybackMemoryStore
        let legacyProfile = SeriesPlaybackProfile(preferredSpeed: 1.75, preferredSubLang: "chi")
        let legacyData = try JSONEncoder().encode(["series-legacy": legacyProfile])
        sandbox.defaults.set(legacyData, forKey: "lutra_series_playback_memory_v1")

        let memory = SeriesPlaybackMemoryStore(defaults: sandbox.defaults)
        XCTAssertNil(
            memory.profile(for: "series-legacy", profileID: "profile-new"),
            "Unowned v1 series playback preferences must NOT be auto-inherited"
        )

        // Seed unowned legacy subtitle directory directly under rootDir/<itemId>
        let legacyItemDir = sandbox.subtitleDir.appendingPathComponent("item-legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyItemDir, withIntermediateDirectories: true)
        let legacySubFile = legacyItemDir.appendingPathComponent("sub_old.srt")
        try Data("1\n00:00:01,000 --> 00:00:02,000\nOld\n".utf8).write(to: legacySubFile)
        let legacyEntry = SavedLocalSubtitle(
            id: "old-1",
            displayTitle: "Legacy",
            languageBadge: "简体",
            langCode: "chi",
            formatExt: "srt",
            fileName: "sub_old.srt",
            savedAt: Date(),
            isSelectedDefault: true
        )
        try JSONEncoder().encode([legacyEntry]).write(to: legacyItemDir.appendingPathComponent("manifest.json"))

        let subService = OnlineSubtitleService(
            rootDirectory: sandbox.subtitleDir,
            tempUTF8RootDirectory: sandbox.subtitleTempDir,
            credentialStore: sandbox.credentialStore,
            proxy: nil
        )
        XCTAssertTrue(
            subService.savedSubtitles(for: "item-legacy", profileID: "profile-new").isEmpty,
            "Unowned legacy subtitle directory must NOT be auto-inherited"
        )
    }

    func testLoggedOutPreferencesRefuseDefaultFallback() {
        sandbox.defaults.set(["lib-secret"], forKey: "emby_hidden_libs_default")
        sandbox.defaults.set(["resume-secret"], forKey: "emby_hidden_resume_default")
        sandbox.defaults.set(["lib-1", "lib-2"], forKey: "emby_ordered_libs_default")

        let svc = sandbox.makeEmbyService(autoRestore: false)
        XCTAssertNil(svc.activeProfileId)
        XCTAssertTrue(svc.loadHiddenLibraryIds().isEmpty, "Logged-out state must not read default fallback key")
        XCTAssertTrue(svc.loadHiddenResumeIds().isEmpty)
        XCTAssertTrue(svc.loadOrderedLibraryIds().isEmpty)

        // Attempt to mutate while logged out should not write to _default keys
        svc.toggleLibraryVisibility("lib-new")
        XCTAssertEqual(sandbox.defaults.stringArray(forKey: "emby_hidden_libs_default"), ["lib-secret"])
    }
}
