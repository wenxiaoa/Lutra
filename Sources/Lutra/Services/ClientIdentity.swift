import Foundation

// MARK: - Single Source of Truth for App Version & HTTP Client Identity (macOS + tvOS)

enum ClientIdentity {
    static let clientName = "CineTV"
    static let fallbackVersion = "1.4.1"
    static let fallbackBuild = "23"

    static var deviceName: String {
        #if os(tvOS)
        return "Apple TV"
        #else
        return "Mac"
        #endif
    }

    static var appVersion: String {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !trimmed.contains("$(") {
                return trimmed
            }
        }
        return fallbackVersion
    }

    static var buildNumber: String {
        if let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
            let trimmed = b.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !trimmed.contains("$(") {
                return trimmed
            }
        }
        return fallbackBuild
    }

    static var bundleIdentifier: String {
        if let bid = Bundle.main.bundleIdentifier, !bid.isEmpty {
            return bid
        }
        #if os(tvOS)
        return "com.local.lutra.tv"
        #else
        return "com.local.lutra.mac"
        #endif
    }

    static var userAgent: String {
        #if os(tvOS)
        return "LutraTV/\(appVersion) (AppleTV; arm64)"
        #else
        return "Lutra/\(appVersion) (Macintosh; arm64)"
        #endif
    }

    static var metadataUserAgent: String {
        #if os(tvOS)
        return "LutraTV/\(appVersion) (tvOS; Apple Silicon)"
        #else
        return "Lutra/\(appVersion) (macOS; Apple Silicon)"
        #endif
    }

    static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    static func embyAuthorizationHeader(deviceId: String, token: String? = nil) -> String {
        let base = "MediaBrowser Client=\"\(clientName)\", Device=\"\(deviceName)\", DeviceId=\"\(deviceId)\", Version=\"\(appVersion)\""
        if let token, !token.isEmpty {
            return "\(base), Token=\"\(token)\""
        }
        return base
    }
}
