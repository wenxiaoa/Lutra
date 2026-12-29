import Foundation
import Security
import XCTest
@testable import Lutra

@MainActor
final class AuthRestorationTests: XCTestCase {
    private var sandbox: IsolatedTestSandbox!

    override func setUpWithError() throws {
        sandbox = try IsolatedTestSandbox(name: "AuthRestoration")
    }

    override func tearDown() {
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
            username: "user_\(name)",
            accessToken: "",
            lastConnectedAt: Date()
        )
    }

    private func seedSavedProfiles(_ profiles: [SavedServerProfile], activeId: String?) throws {
        let data = try JSONEncoder().encode(profiles)
        sandbox.defaults.set(data, forKey: "emby_saved_profiles_v1")
        if let activeId {
            sandbox.defaults.set(activeId, forKey: "emby_active_profile_id")
        } else {
            sandbox.defaults.removeObject(forKey: "emby_active_profile_id")
        }
    }

    func testSingleAccountLogoutAndRestartDoesNotAutoLogin() throws {
        let p1 = makeProfile(id: "p1", name: "Home", host: "server-home.local", userId: "u1")
        try seedSavedProfiles([p1], activeId: p1.id)
        sandbox.credentialStore.seedToken("tok_p1", for: p1.id)

        let svc1 = sandbox.makeEmbyService(autoRestore: true)
        XCTAssertTrue(svc1.isLoggedIn)
        XCTAssertEqual(svc1.activeProfileId, "p1")

        svc1.logout()
        XCTAssertFalse(svc1.isLoggedIn)
        XCTAssertNil(svc1.activeProfileId)
        XCTAssertEqual(svc1.savedServers.count, 1, "Logout must retain saved server card")

        let svc2 = sandbox.makeEmbyService(autoRestore: true)
        XCTAssertFalse(svc2.isLoggedIn, "Restart after explicit logout must NOT auto-login")
        XCTAssertNil(svc2.activeProfileId)
        XCTAssertEqual(svc2.savedServers.count, 1)
    }

    func testMultiAccountLogoutAndRestartDoesNotAutoLogin() throws {
        let p1 = makeProfile(id: "p1", name: "ServerA", host: "server-a.local", userId: "u1")
        let p2 = makeProfile(id: "p2", name: "ServerB", host: "server-b.local", userId: "u2")
        try seedSavedProfiles([p1, p2], activeId: p2.id)
        sandbox.credentialStore.seedToken("tok_p1", for: p1.id)
        sandbox.credentialStore.seedToken("tok_p2", for: p2.id)

        let svc1 = sandbox.makeEmbyService(autoRestore: true)
        XCTAssertTrue(svc1.isLoggedIn)
        XCTAssertEqual(svc1.activeProfileId, "p2")

        svc1.logout()
        XCTAssertFalse(svc1.isLoggedIn)
        XCTAssertEqual(svc1.savedServers.count, 2)

        let svc2 = sandbox.makeEmbyService(autoRestore: true)
        XCTAssertFalse(svc2.isLoggedIn, "Restart after multi-account logout must NOT auto-login")
        XCTAssertNil(svc2.activeProfileId)
        XCTAssertEqual(svc2.savedServers.count, 2)
    }

    func testDeletingLastAccountPersistsEmptyAndDoesNotResurrectOnRestart() throws {
        let p1 = makeProfile(id: "p1", name: "Only", host: "server-only.local", userId: "u1")
        try seedSavedProfiles([p1], activeId: p1.id)
        sandbox.credentialStore.seedToken("tok_p1", for: p1.id)

        let svc1 = sandbox.makeEmbyService(autoRestore: true)
        XCTAssertTrue(svc1.isLoggedIn)

        svc1.deleteServerProfile(p1)
        XCTAssertFalse(svc1.isLoggedIn)
        XCTAssertTrue(svc1.savedServers.isEmpty)
        XCTAssertNil(svc1.activeProfileId)
        XCTAssertNil(sandbox.credentialStore.storedToken(for: p1.id))

        let svc2 = sandbox.makeEmbyService(autoRestore: true)
        XCTAssertFalse(svc2.isLoggedIn)
        XCTAssertTrue(svc2.savedServers.isEmpty, "Deleting last profile must persist empty list across restarts")
        XCTAssertNil(svc2.activeProfileId)
    }

    func testDeletingInactiveAccountDoesNotResetActiveSession() throws {
        let p1 = makeProfile(id: "p1", name: "Active", host: "server-a.local", userId: "u1")
        let p2 = makeProfile(id: "p2", name: "Inactive", host: "server-b.local", userId: "u2")
        try seedSavedProfiles([p1, p2], activeId: p1.id)
        sandbox.credentialStore.seedToken("tok_p1", for: p1.id)
        sandbox.credentialStore.seedToken("tok_p2", for: p2.id)

        let svc = sandbox.makeEmbyService(autoRestore: true)
        let stampBefore = try XCTUnwrap(svc.currentStamp())
        XCTAssertEqual(stampBefore.profileID, "p1")

        svc.deleteServerProfile(p2)

        XCTAssertTrue(svc.isLoggedIn)
        XCTAssertEqual(svc.activeProfileId, "p1")
        XCTAssertEqual(svc.currentStamp(), stampBefore, "Deleting inactive profile must not bump active epoch")
        XCTAssertEqual(svc.savedServers.map(\.id), ["p1"])
        XCTAssertNil(sandbox.credentialStore.storedToken(for: "p2"))
        XCTAssertEqual(sandbox.credentialStore.storedToken(for: "p1"), "tok_p1")
    }

    func testKeychainReadFailureDoesNotDeleteProfileAndShowsWarning() throws {
        let p1 = makeProfile(id: "p1", name: "Protected", host: "server-a.local", userId: "u1")
        try seedSavedProfiles([p1], activeId: p1.id)
        sandbox.credentialStore.readResultOverride = { account in
            if account == "p1" {
                return .failure(errSecInteractionNotAllowed)
            }
            return nil
        }

        let svc = sandbox.makeEmbyService(autoRestore: true)
        XCTAssertFalse(svc.isLoggedIn, "Must stay logged out when Keychain read fails")
        XCTAssertEqual(svc.savedServers.count, 1, "Keychain read failure must NOT delete saved profile")
        XCTAssertNotNil(svc.credentialWarning)
        XCTAssertTrue(svc.credentialWarning?.contains("\(errSecInteractionNotAllowed)") == true)
    }
}

extension AuthRestorationTests {
    func testAuditMigrationFromMac132Logout() throws {
        // State written by macOS main v1.3.2 logout: saved card + credential,
        // no active id, no explicit-logout flag on a fresh v1.3.2 install.
        let profile = makeProfile(id: "p1", name: "Home", host: "server-home.local", userId: "u1")
        try seedSavedProfiles([profile], activeId: nil)
        sandbox.defaults.removeObject(forKey: "emby_explicit_logout_v1")
        sandbox.credentialStore.seedToken("synthetic", for: profile.id)
        let service = sandbox.makeEmbyService(autoRestore: true)
        XCTAssertEqual(service.savedServers.count, 1)
        XCTAssertFalse(service.isLoggedIn, "Do not implicitly sign in when upgrading from v1.3.2 logout state")
    }
}
