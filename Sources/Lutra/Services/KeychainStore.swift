import Foundation
import Security

// MARK: - Hardware-Backed Keychain Credential Store & Testable Protocol

enum KeychainReadResult: Equatable, Sendable {
    case found(String)
    case notFound
    case failure(OSStatus)
}

protocol CredentialStoring: Sendable {
    @discardableResult
    func saveToken(_ token: String, for profileId: String) -> OSStatus
    func readTokenResult(for profileId: String) -> KeychainReadResult
    @discardableResult
    func deleteToken(for profileId: String) -> OSStatus
}

extension CredentialStoring {
    func readToken(for profileId: String) -> String? {
        if case .found(let token) = readTokenResult(for: profileId) {
            return token
        }
        return nil
    }
}

struct SystemCredentialStore: CredentialStoring {
    init() {}

    @discardableResult
    func saveToken(_ token: String, for profileId: String) -> OSStatus {
        KeychainStore.saveToken(token, for: profileId)
    }

    func readTokenResult(for profileId: String) -> KeychainReadResult {
        KeychainStore.readTokenResult(for: profileId)
    }

    @discardableResult
    func deleteToken(for profileId: String) -> OSStatus {
        KeychainStore.deleteToken(for: profileId)
    }
}

enum KeychainStore {
    // Preserve exact serviceName so existing credentials remain readable across upgrades.
    private static let serviceName = "com.local.lutra.mac.credentials"

    @discardableResult
    static func saveToken(_ token: String, for profileId: String) -> OSStatus {
        guard !token.isEmpty, !profileId.isEmpty, let data = token.data(using: .utf8) else {
            return errSecParam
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
            return errSecSuccess
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData] = data
            addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return errSecSuccess
            }
            if addStatus == errSecDuplicateItem {
                // Concurrent insert won the race; retry update once.
                let retryStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
                if retryStatus != errSecSuccess {
                    logError("SecItemUpdate retry failed", status: retryStatus)
                }
                return retryStatus
            }
            logError("SecItemAdd failed", status: addStatus)
            return addStatus
        }

        logError("SecItemUpdate failed", status: updateStatus)
        return updateStatus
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
            logError("SecItemCopyMatching failed", status: status)
            return .failure(status)
        }
        guard let data = result as? Data,
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty else {
            logError("SecItemCopyMatching returned invalid payload", status: errSecDecode)
            return .failure(errSecDecode)
        }
        return .found(str)
    }

    static func readToken(for profileId: String) -> String? {
        if case .found(let token) = readTokenResult(for: profileId) {
            return token
        }
        return nil
    }

    @discardableResult
    static func deleteToken(for profileId: String) -> OSStatus {
        guard !profileId.isEmpty else { return errSecParam }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: profileId
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            logError("SecItemDelete failed", status: status)
        }
        return status
    }

    static func userFacingWarning(action: String, status: OSStatus) -> String {
        let desc = statusMessage(status)
        if status == errSecMissingEntitlement {
            return "\(action)失败（OSStatus \(status)：\(desc)）。当前重签名包缺少钥匙串访问权限，本次会话仍可继续使用，但重启后需要重新登录；请检查签名证书的 Keychain Entitlement。"
        }
        return "\(action)失败（OSStatus \(status)：\(desc)）。本次会话仍可继续使用，但重启后可能需要重新登录；请检查系统钥匙串解锁与访问权限。"
    }

    static func statusMessage(_ status: OSStatus) -> String {
        #if os(macOS)
        return (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
        #else
        switch status {
        case errSecSuccess: return "noErr"
        case errSecItemNotFound: return "errSecItemNotFound"
        case errSecMissingEntitlement: return "errSecMissingEntitlement"
        case errSecInteractionNotAllowed: return "errSecInteractionNotAllowed"
        case errSecAuthFailed: return "errSecAuthFailed"
        case errSecDuplicateItem: return "errSecDuplicateItem"
        case errSecParam: return "errSecParam"
        default: return "OSStatus \(status)"
        }
        #endif
    }

    private static func logError(_ context: String, status: OSStatus) {
        let message = statusMessage(status)
        fputs("[KeychainStore] \(context): OSStatus \(status) (\(message))\n", stderr)
    }
}
