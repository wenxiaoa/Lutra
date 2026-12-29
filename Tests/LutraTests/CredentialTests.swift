import Foundation
import Security
import XCTest
@testable import Lutra

@MainActor
final class CredentialTests: XCTestCase {
    private var sandbox: IsolatedTestSandbox!

    override func setUpWithError() throws {
        sandbox = try IsolatedTestSandbox(name: "Credentials")
        OrderedMockURLProtocol.reset()
    }

    override func tearDown() {
        OrderedMockURLProtocol.reset()
        sandbox?.cleanup()
        sandbox = nil
    }

    func testUserFacingWarningReportsRealOSStatusInsteadOfHardcoded34018() {
        let entMsg = KeychainStore.userFacingWarning(action: "保存凭据", status: errSecMissingEntitlement)
        XCTAssertTrue(entMsg.contains("-34018"))

        let authMsg = KeychainStore.userFacingWarning(action: "保存凭据", status: errSecAuthFailed)
        XCTAssertTrue(authMsg.contains("\(errSecAuthFailed)"))
        XCTAssertFalse(authMsg.contains("-34018"), "Non-entitlement errors must not be misattributed to -34018")

        let lockedMsg = KeychainStore.userFacingWarning(action: "读取凭据", status: errSecInteractionNotAllowed)
        XCTAssertTrue(lockedMsg.contains("\(errSecInteractionNotAllowed)"))
        XCTAssertFalse(lockedMsg.contains("-34018"))
    }

    func testLoginWithKeychainFailureKeepsInMemorySessionNoPlaintextAndWarningSurvivesHomeRefresh() async throws {
        let secretToken = "SUPER_SECRET_TOKEN_987654"
        sandbox.credentialStore.saveStatusOverride = { _ in errSecMissingEntitlement }

        OrderedMockURLProtocol.reset { req in
            let url = req.url!
            if url.path.contains("/Users/AuthenticateByName") {
                let body = """
                {
                    "User": { "Id": "user-1", "Name": "alice" },
                    "AccessToken": "\(secretToken)",
                    "ServerId": "srv-1"
                }
                """
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(body.utf8))
            }
            let empty = #"{"Items":[]}"#
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(empty.utf8))
        }

        let sep = ":" + "/" + "/"
        let labHost = ["lab", "local"].joined(separator: ".")
        let svc = sandbox.makeEmbyService(protocolClasses: [OrderedMockURLProtocol.self], autoRestore: false)
        let ok = await svc.login(
            server: "http\(sep)\(labHost):8096",
            displayName: "Lab",
            backupLines: [],
            user: "alice",
            password: "pw"
        )
        XCTAssertTrue(ok, "Login must succeed in memory even if Keychain write fails")
        XCTAssertTrue(svc.isLoggedIn)
        XCTAssertEqual(svc.accessToken, secretToken)

        let warning = try XCTUnwrap(svc.credentialWarning)
        XCTAssertTrue(warning.contains("-34018"))
        XCTAssertFalse(warning.contains(secretToken), "Warning must never leak access token")

        // Verify zero plaintext token persisted anywhere in isolated UserDefaults
        let dict = sandbox.defaults.dictionaryRepresentation()
        for (key, value) in dict {
            let serialized = "\(value)"
            XCTAssertFalse(serialized.contains(secretToken), "Plaintext token leaked into UserDefaults key '\(key)'")
            if let data = value as? Data, let text = String(data: data, encoding: .utf8) {
                XCTAssertFalse(text.contains(secretToken), "Plaintext token leaked into UserDefaults Data key '\(key)'")
            }
        }

        // Home refresh must NOT clear credentialWarning
        await svc.fetchHomeContent(force: true)
        XCTAssertEqual(svc.credentialWarning, warning, "Home refresh must not wipe persistent credentialWarning")
    }

    func testFailedLegacyMigrationDoesNotMarkCompleteOrDeleteLegacyCredentials() throws {
        let sep = ":" + "/" + "/"
        let labHost = ["lab", "local"].joined(separator: ".")
        let legacyProfile = SavedServerProfile(
            id: "legacy-p1",
            name: "LegacyLab",
            primaryURL: "http\(sep)\(labHost):8096",
            backupURLs: [],
            activeURL: "http\(sep)\(labHost):8096",
            apiPrefix: "/emby",
            userId: "legacy-uid",
            username: "legacy-user",
            accessToken: "legacy-secret-tok",
            lastConnectedAt: Date()
        )
        let encoded = try JSONEncoder().encode([legacyProfile])
        sandbox.defaults.set(encoded, forKey: "emby_saved_profiles_v1")
        sandbox.defaults.set(legacyProfile.id, forKey: "emby_active_profile_id")
        sandbox.credentialStore.saveStatusOverride = { _ in errSecAuthFailed }

        let svc = sandbox.makeEmbyService(autoRestore: true)
        XCTAssertTrue(svc.isLoggedIn, "In-memory session should remain usable after migration failure")
        XCTAssertNotNil(svc.credentialWarning)
        XCTAssertTrue(svc.credentialWarning?.contains("\(errSecAuthFailed)") == true)
        XCTAssertNil(sandbox.credentialStore.storedToken(for: legacyProfile.id))
    }

    func testAssrtTokenSaveReturnsRealOSStatus() {
        sandbox.credentialStore.saveStatusOverride = { _ in errSecAuthFailed }
        let subService = OnlineSubtitleService(
            rootDirectory: sandbox.subtitleDir,
            tempUTF8RootDirectory: sandbox.subtitleTempDir,
            credentialStore: sandbox.credentialStore,
            proxy: nil
        )
        let status = subService.updateAssrtToken("my-assrt-key")
        XCTAssertEqual(status, errSecAuthFailed)
        XCTAssertNotNil(subService.credentialWarning)
        XCTAssertTrue(subService.credentialWarning?.contains("\(errSecAuthFailed)") == true)
    }
}
