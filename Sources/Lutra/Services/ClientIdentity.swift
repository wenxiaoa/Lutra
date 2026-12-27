import Foundation

// MARK: - Single Source of Truth for App Version & HTTP Client Identity

enum ClientIdentity {
    static let clientName = "CineTV"
    static let deviceName = "Mac"
    static let fallbackVersion = "1.3.1"
    static let fallbackBuild = "15"

    static var appVersion: String {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
           !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return v
        }
        return fallbackVersion
    }

    static var buildNumber: String {
        if let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
           !b.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return b
        }
        return fallbackBuild
    }

    static var bundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? "com.local.lutra.mac"
    }

    static var userAgent: String {
        "\(clientName)/\(appVersion) (Macintosh; arm64)"
    }

    static var metadataUserAgent: String {
        "Lutra/\(appVersion) (macOS; Apple Silicon)"
    }

    static func embyAuthorizationHeader(deviceId: String, token: String?) -> String {
        let base = "MediaBrowser Client=\"\(clientName)\", Device=\"\(deviceName)\", DeviceId=\"\(deviceId)\", Version=\"\(appVersion)\""
        if let token, !token.isEmpty {
            return "\(base), Token=\"\(token)\""
        }
        return base
    }
}
