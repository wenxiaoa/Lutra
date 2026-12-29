import Foundation
import XCTest
@testable import Lutra

@MainActor
final class IsolationTests: XCTestCase {
    private var sandbox: IsolatedTestSandbox!

    override func setUpWithError() throws {
        sandbox = try IsolatedTestSandbox(name: "Isolation")
        OrderedMockURLProtocol.reset()
    }

    override func tearDown() {
        OrderedMockURLProtocol.reset()
        sandbox?.cleanup()
        sandbox = nil
    }

    private func makeProfile(id: String, name: String, host: String, userId: String) -> SavedServerProfile {
        let sep = ":" + "/" + "/"
        let url = "http\(sep)\(host):8096"
        return SavedServerProfile(
            id: id,
            name: name,
            primaryURL: url,
            backupURLs: [],
            activeURL: url,
            apiPrefix: "/emby",
            userId: userId,
            username: name,
            accessToken: "",
            lastConnectedAt: Date()
        )
    }

    func testDelayedDetailAndFavoriteResponsesAcrossSwitchDoNotContaminateNewAccount() async throws {
        let hostA = ["server-a", "local"].joined(separator: ".")
        let hostB = ["server-b", "local"].joined(separator: ".")
        let pA = makeProfile(id: "prof-A", name: "A", host: hostA, userId: "userA")
        let pB = makeProfile(id: "prof-B", name: "B", host: hostB, userId: "userB")
        sandbox.credentialStore.seedToken("tokA", for: pA.id)
        sandbox.credentialStore.seedToken("tokB", for: pB.id)
        sandbox.defaults.set(try JSONEncoder().encode([pA, pB]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(pA.id, forKey: "emby_active_profile_id")

        let detailGate = DispatchSemaphore(value: 0)
        let detailEntered = AsyncSignal()
        let favGate = DispatchSemaphore(value: 0)
        let favEntered = AsyncSignal()

        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            if url.host == hostA && url.path.contains("/Items/item-1") {
                Task { await detailEntered.signal() }
                _ = detailGate.wait(timeout: .now() + 5)
                let body = #"{"Id":"item-1","Name":"FromServerA","Type":"Movie","UserData":{"IsFavorite":true,"Played":true}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            if url.host == hostA && url.path.contains("/FavoriteItems/item-fav") {
                Task { await favEntered.signal() }
                _ = favGate.wait(timeout: .now() + 5)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
            }
            if url.host == hostB && url.path.contains("/Items/item-1") {
                let body = #"{"Id":"item-1","Name":"FromServerB","Type":"Movie","UserData":{"IsFavorite":false,"Played":false}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"Items":[]}"#.utf8))
        }

        let svc = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
        XCTAssertEqual(svc.activeProfileId, "prof-A")

        let detailTaskA = Task { await svc.fetchItemDetail(itemId: "item-1") }
        let favTaskA = Task { await svc.setFavorite(itemId: "item-fav", favorite: true) }

        await detailEntered.wait()
        await favEntered.wait()

        // Switch A -> B while A's requests are in-flight
        svc.applyProfile(pB)
        XCTAssertEqual(svc.activeProfileId, "prof-B")
        XCTAssertFalse(svc.favoriteItemIds.contains("item-fav"))
        XCTAssertFalse(svc.playedItemIds.contains("item-1"))

        // Release A's delayed responses
        detailGate.signal()
        favGate.signal()

        let staleDetail = await detailTaskA.value
        let staleFavOk = await favTaskA.value

        XCTAssertNil(staleDetail, "Stale detail response from A must be discarded after switch to B")
        XCTAssertFalse(staleFavOk, "Stale favorite response from A must be discarded after switch to B")
        XCTAssertFalse(svc.favoriteItemIds.contains("item-fav"), "Account B must not receive Account A favorite mutation")
        XCTAssertFalse(svc.playedItemIds.contains("item-1"), "Account B must not receive Account A played mutation")

        // Switch B -> A (new epoch) and confirm A's earlier response still cannot contaminate
        svc.applyProfile(pA)
        XCTAssertEqual(svc.activeProfileId, "prof-A")
    }

    func testMidSeasonPlayedSwitchDoesNotWriteToNewAccount() async throws {
        let hostA = ["server-a", "local"].joined(separator: ".")
        let hostB = ["server-b", "local"].joined(separator: ".")
        let pA = makeProfile(id: "prof-A", name: "A", host: hostA, userId: "userA")
        let pB = makeProfile(id: "prof-B", name: "B", host: hostB, userId: "userB")
        sandbox.credentialStore.seedToken("tokA", for: pA.id)
        sandbox.credentialStore.seedToken("tokB", for: pB.id)
        sandbox.defaults.set(try JSONEncoder().encode([pA, pB]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(pA.id, forKey: "emby_active_profile_id")

        let ep1Entered = AsyncSignal()
        let ep1Gate = DispatchSemaphore(value: 0)

        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            if url.path.contains("/PlayedItems/season-1") {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path.contains("/PlayedItems/ep-1") {
                Task { await ep1Entered.signal() }
                _ = ep1Gate.wait(timeout: .now() + 5)
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }

        let svc = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
        let seasonTask = Task {
            await svc.setSeasonPlayed(seasonId: "season-1", episodeIds: ["ep-1", "ep-2", "ep-3"], played: true)
        }

        await ep1Entered.wait()

        // Switch to B mid-season-update
        svc.applyProfile(pB)
        ep1Gate.signal()

        let result = await seasonTask.value
        XCTAssertFalse(result)
        XCTAssertEqual(svc.activeProfileId, "prof-B")
        XCTAssertFalse(svc.playedItemIds.contains("ep-1"))
        XCTAssertFalse(svc.playedItemIds.contains("ep-2"))
        XCTAssertFalse(svc.playedItemIds.contains("ep-3"))

        let recorded = OrderedMockURLProtocol.snapshotRecordedRequests()
        let writesToB = recorded.filter { $0.url?.host == hostB && $0.url?.path.contains("/PlayedItems/") == true }
        XCTAssertTrue(writesToB.isEmpty, "Season played retry must NEVER send write requests to new account B")
    }

    func testDeletingProfileCancelsPendingSnapshotWriteAndRemovesSnapshotFile() async throws {
        let hostA = ["server-a", "local"].joined(separator: ".")
        let pA = makeProfile(id: "prof-A", name: "A", host: hostA, userId: "userA")
        sandbox.credentialStore.seedToken("tokA", for: pA.id)
        sandbox.defaults.set(try JSONEncoder().encode([pA]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(pA.id, forKey: "emby_active_profile_id")

        let svc = sandbox.makeEmbyService(autoRestore: true)
        let snapshotURL = try XCTUnwrap(svc.homeSnapshotFileURL(for: pA.id))

        // Schedule a snapshot write then immediately delete profile
        svc.persistCurrentHomeSnapshot(for: pA.id, delayNanoseconds: 200_000_000)
        svc.deleteServerProfile(pA)
        await svc.drainSnapshotOperationsForTesting()

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: snapshotURL.path),
            "Queued snapshot write must not resurrect snapshot file after profile deletion"
        )
    }

    func testHidingAllLibrariesLeavesHomeShelvesEmpty() async throws {
        let hostA = ["server-a", "local"].joined(separator: ".")
        let pA = makeProfile(id: "prof-A", name: "A", host: hostA, userId: "userA")
        sandbox.credentialStore.seedToken("tokA", for: pA.id)
        sandbox.defaults.set(try JSONEncoder().encode([pA]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(pA.id, forKey: "emby_active_profile_id")

        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            if url.path.contains("/Views") {
                let body = #"{"Items":[{"Id":"lib-1","Name":"Movies","Type":"CollectionFolder","CollectionType":"movies"}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            if url.path.contains("/Items/Latest") {
                let body = #"{"Items":[{"Id":"m-1","Name":"Sample Movie","Type":"Movie"}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"Items":[]}"#.utf8))
        }

        let svc = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
        await svc.fetchHomeContent(force: true)
        XCTAssertEqual(svc.libraries.map(\.Id), ["lib-1"])
        XCTAssertFalse(svc.librarySections.isEmpty)

        svc.toggleLibraryVisibility("lib-1")
        await svc.fetchHomeContent(force: true)
        XCTAssertTrue(svc.librarySections.isEmpty, "When all libraries are hidden, home shelves must remain empty")
        XCTAssertTrue(svc.latestMovies.isEmpty, "When all libraries are hidden, latestMovies must not fall back to global items")
        XCTAssertTrue(svc.latestShows.isEmpty, "When all libraries are hidden, latestShows must not fall back to global items")
    }
}

extension IsolationTests {
    func testAuditOtherSeasonFetchThenSwitchAccount() async throws {
        let a = makeProfile(id: "a", name: "A", host: "a.example", userId: "a")
        let b = makeProfile(id: "b", name: "B", host: "b.example", userId: "b")
        sandbox.credentialStore.seedToken("mock-A", for: a.id)
        sandbox.credentialStore.seedToken("mock-B", for: b.id)
        sandbox.defaults.set(try JSONEncoder().encode([a, b]), forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(a.id, forKey: "emby_active_profile_id")
        let entered = expectation(description: "Fetching non-selected season for profile A")
        let gate = DispatchSemaphore(value: 0)
        OrderedMockURLProtocol.reset { request in
            let url = request.url!
            if url.host == "a.example" && url.path.hasSuffix("/Episodes") {
                entered.fulfill()
                _ = gate.wait(timeout: .now() + 5)
                let body = #"{"Items":[{"Id":"ep","Type":"Episode","Name":"Ep"}],"TotalRecordCount":1}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            let code = url.path.contains("/PlayedItems/") ? 204 : 503
            return (HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, Data())
        }
        let service = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: true)
        let series = try JSONDecoder().decode(EmbyItem.self, from: Data(#"{"Id":"series","Type":"Series","Name":"Series"}"#.utf8))
        let other = try JSONDecoder().decode(EmbyItem.self, from: Data(#"{"Id":"other","Type":"Season","Name":"Season 2"}"#.utf8))
        let view = MediaDetailView(item: series, emby: service, onPlay: { _ in }, onOpenItem: { _ in })
        let action = Task { await view.testAuditMarkOtherSeason(seriesId: series.Id, season: other) }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(service.applyProfile(b))
        gate.signal()
        await action.value
        let writes = OrderedMockURLProtocol.snapshotRecordedRequests().filter {
            $0.url?.host == "b.example" && $0.url?.path.contains("/PlayedItems/") == true
        }
        XCTAssertEqual(writes.map { ($0.httpMethod ?? "") + " " + ($0.url?.path ?? "") }, [],
                       "A's season action must not be submitted to B")
        XCTAssertFalse(service.playedItemIds.contains(other.Id), "B's local history must stay unchanged")
    }
}
