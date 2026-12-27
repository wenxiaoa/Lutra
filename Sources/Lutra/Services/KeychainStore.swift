import Foundation
import Security

// MARK: - Hardware-Backed macOS Keychain Credential Store
// Preserves real OSStatus codes instead of flattening failures or falling back to plaintext UserDefaults.

enum KeychainReadResult: Equatable, Sendable {
    case found(String)
    case notFound
    case failure(OSStatus)
}

enum KeychainWriteResult: Equatable, Sendable {
    case success
    case invalidInput
    case failure(OSStatus)

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .success: return nil
        case .invalidInput: return "凭据内容或账号标识无效"
        case .failure(let status): return KeychainStore.describeStatus(status)
        }
    }
}

enum KeychainStore {
    private static let serviceName = "com.local.lutra.mac.credentials"

    static func describeStatus(_ status: OSStatus) -> String {
        switch status {
        case errSecItemNotFound:
            return "钥匙串中未找到对应凭据（OSStatus \(status)）"
        case errSecAuthFailed:
            return "钥匙串认证失败（OSStatus \(status)）"
        case errSecInteractionNotAllowed:
            return "当前环境不允许访问钥匙串（OSStatus \(status)）"
        case errSecDuplicateItem:
            return "钥匙串凭据项冲突（OSStatus \(status)）"
        case -34018:
            return "钥匙串权限/Entitlement 缺失（OSStatus -34018）"
        default:
            return "钥匙串操作失败（OSStatus \(status)）"
        }
    }

    static func saveTokenResult(_ token: String, for profileId: String) -> KeychainWriteResult {
        guard !token.isEmpty, !profileId.isEmpty, let data = token.data(using: .utf8) else {
            return .invalidInput
        }

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: profileId
        ]

        let attributesToUpdate: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return .success
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData] = data
            addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            return addStatus == errSecSuccess ? .success : .failure(addStatus)
        }

        return .failure(updateStatus)
    }

    static func readTokenResult(for profileId: String) -> KeychainReadResult {
        guard !profileId.isEmpty else { return .notFound }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: profileId,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return .notFound
        }
        guard status == errSecSuccess else {
            return .failure(status)
        }
        guard let data = result as? Data,
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty else {
            return .notFound
        }
        return .found(str)
    }

    @discardableResult
    static func deleteTokenResult(for profileId: String) -> OSStatus {
        guard !profileId.isEmpty else { return errSecParam }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: profileId
        ]
        return SecItemDelete(query as CFDictionary)
    }

    @discardableResult
    static func saveToken(_ token: String, for profileId: String) -> Bool {
        saveTokenResult(token, for: profileId).isSuccess
    }

    static func readToken(for profileId: String) -> String? {
        if case .found(let token) = readTokenResult(for: profileId) {
            return token
        }
        return nil
    }

    static func deleteToken(for profileId: String) {
        _ = deleteTokenResult(for: profileId)
    }
}
