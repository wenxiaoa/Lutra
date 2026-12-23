import Foundation
import Security

// MARK: - Hardware-Backed macOS Keychain Credential Store
// Stores sensitive Emby/Terminus accessTokens encrypted in macOS Keychain instead of plaintext UserDefaults plist.

enum KeychainStore {
    private static let serviceName = "com.local.lutra.mac.credentials"

    @discardableResult
    static func saveToken(_ token: String, for profileId: String) -> Bool {
        guard !token.isEmpty, !profileId.isEmpty, let data = token.data(using: .utf8) else {
            return false
        }

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: profileId
        ]

        let attributesToUpdate: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData] = data
            addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return true
            }
            if addStatus == errSecDuplicateItem {
                // Concurrent insert won the race; retry update once.
                let retryStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
                if retryStatus == errSecSuccess {
                    return true
                }
                logError("SecItemUpdate retry failed", status: retryStatus)
                return false
            }
            logError("SecItemAdd failed", status: addStatus)
            return false
        }

        logError("SecItemUpdate failed", status: updateStatus)
        return false
    }

    static func readToken(for profileId: String) -> String? {
        guard !profileId.isEmpty else { return nil }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: profileId,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty else {
            if status != errSecItemNotFound && status != errSecSuccess {
                logError("SecItemCopyMatching failed", status: status)
            }
            return nil
        }
        return str
    }

    static func deleteToken(for profileId: String) {
        guard !profileId.isEmpty else { return }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: profileId
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            logError("SecItemDelete failed", status: status)
        }
    }

    private static func logError(_ context: String, status: OSStatus) {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "unknown"
        fputs("[KeychainStore] \(context): OSStatus \(status) (\(message))\n", stderr)
    }
}
