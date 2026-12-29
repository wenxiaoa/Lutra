import Foundation
import OSLog

// MARK: - Sanitized Diagnostics Logger (Zero Tokens, Zero Hosts, Zero UIDs, Zero Titles)

struct DiagnosticEvent: Sendable, Equatable {
    let timestamp: Date
    let category: String
    let routeTemplate: String
    let statusCode: Int?
    let durationMs: Int?
    let outcome: String
}

final class DiagnosticsLogger: @unchecked Sendable {
    static let shared = DiagnosticsLogger()

    static let maxEvents = 80
    private static var subsystem: String { ClientIdentity.bundleIdentifier }
    private static var platformLabel: String {
        #if os(tvOS)
        return "tvOS"
        #else
        return "macOS"
        #endif
    }

    private let networkLogger = Logger(subsystem: subsystem, category: "network")
    private let playbackLogger = Logger(subsystem: subsystem, category: "playback")
    private let subtitleLogger = Logger(subsystem: subsystem, category: "subtitle")
    private let cacheLogger = Logger(subsystem: subsystem, category: "cache")

    private let lock = NSLock()
    private var ringBuffer: [DiagnosticEvent] = []

    private static let staticRouteSegments: Set<String> = [
        "emby", "users", "items", "shows", "videos", "audio", "subtitles", "seasons",
        "genres", "persons", "remotesearch", "views", "resume", "latest", "playbackinfo",
        "episodes", "similar", "nextup", "playeditems", "favoriteitems", "images",
        "primary", "backdrop", "thumb", "logo", "chapter", "authenticatebyname",
        "public", "info", "sessions", "playing", "progress", "stopped", "stream",
        "master.m3u8", "index.bif", "search", "system", "download"
    ]

    private static let idParentSegments: Set<String> = [
        "users", "items", "shows", "videos", "audio", "subtitles", "seasons",
        "genres", "persons", "remotesearch", "chapter", "playeditems", "favoriteitems"
    ]

    private init() {}

    func record(
        category: String,
        route: String,
        statusCode: Int? = nil,
        durationMs: Int? = nil,
        outcome: String,
        isError: Bool = false
    ) {
        let safeCategory = Self.sanitizeCategory(category)
        let safeRoute = Self.sanitizeRouteTemplate(route)
        let safeOutcome = Self.sanitizeOutcome(outcome)

        let event = DiagnosticEvent(
            timestamp: Date(),
            category: safeCategory,
            routeTemplate: safeRoute,
            statusCode: statusCode,
            durationMs: durationMs,
            outcome: safeOutcome
        )

        lock.withLock {
            ringBuffer.append(event)
            if ringBuffer.count > Self.maxEvents {
                ringBuffer.removeFirst(ringBuffer.count - Self.maxEvents)
            }
        }

        let logger = logger(for: safeCategory)
        let statusText = statusCode.map(String.init) ?? "-"
        let durText = durationMs.map { "\($0)ms" } ?? "-"
        if isError {
            logger.error("route=\(safeRoute, privacy: .public) status=\(statusText, privacy: .public) dur=\(durText, privacy: .public) outcome=\(safeOutcome, privacy: .public)")
        } else {
            logger.info("route=\(safeRoute, privacy: .public) status=\(statusText, privacy: .public) dur=\(durText, privacy: .public) outcome=\(safeOutcome, privacy: .public)")
        }
    }

    func recentEvents() -> [DiagnosticEvent] {
        lock.withLock { ringBuffer }
    }

    func resetForTesting() {
        lock.withLock {
            ringBuffer.removeAll()
        }
    }

    func exportSanitizedSummary(engineName: String, bufferProfile: String) -> String {
        let events = recentEvents()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var lines: [String] = [
            "Lutra Sanitized Diagnostics (\(Self.platformLabel))",
            "Version: \(ClientIdentity.appVersion) (Build \(ClientIdentity.buildNumber))",
            "OS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Arch: arm64",
            "Engine: \(Self.sanitizeOutcome(engineName))",
            "BufferProfile: \(Self.sanitizeOutcome(bufferProfile))",
            "EventCount: \(events.count)"
        ]

        if events.isEmpty {
            lines.append("Events: (none)")
        } else {
            lines.append("Events:")
            for ev in events {
                let ts = iso.string(from: ev.timestamp)
                let st = ev.statusCode.map { "HTTP \($0)" } ?? "-"
                let dur = ev.durationMs.map { "\($0)ms" } ?? "-"
                lines.append("  [\(ts)] [\(ev.category)] \(ev.routeTemplate) | \(st) | \(dur) | \(ev.outcome)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func sanitizeRouteTemplate(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/" }

        let pathOnly: String = {
            if let comps = URLComponents(string: trimmed), comps.scheme != nil || comps.host != nil {
                return comps.path
            }
            if let qIdx = trimmed.firstIndex(of: "?") {
                return String(trimmed[..<qIdx])
            }
            if let hIdx = trimmed.firstIndex(of: "#") {
                return String(trimmed[..<hIdx])
            }
            return trimmed
        }()

        let rawSegments = pathOnly.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !rawSegments.isEmpty else { return "/" }

        var sanitized: [String] = []
        sanitized.reserveCapacity(rawSegments.count)

        for (idx, seg) in rawSegments.enumerated() {
            let lower = seg.lowercased()
            let prevLower = idx > 0 ? rawSegments[idx - 1].lowercased() : nil

            if staticRouteSegments.contains(lower) {
                sanitized.append(seg)
            } else if let prevLower, idParentSegments.contains(prevLower) {
                sanitized.append("{id}")
            } else if looksLikeDynamicIdentifier(seg) {
                sanitized.append("{id}")
            } else if seg.contains(".") && !["master.m3u8", "index.bif"].contains(lower) {
                // Avoid leaking arbitrary filenames or extensions in paths
                let ext = (seg as NSString).pathExtension.lowercased()
                if ext.isEmpty || ext.count > 8 {
                    sanitized.append("{id}")
                } else {
                    sanitized.append("{file}.\(ext)")
                }
            } else {
                sanitized.append(seg)
            }
        }

        return "/" + sanitized.joined(separator: "/")
    }

    static func sanitizeOutcome(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")

        // Strip full URLs
        if let urlRegex = try? NSRegularExpression(pattern: #"https?://\S+"#, options: [.caseInsensitive]) {
            text = urlRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: "[url]"
            )
        }

        // Strip api_key / token values
        if let secretRegex = try? NSRegularExpression(
            pattern: #"(api_key|token|x-emby-token|password|pw)\s*[=:]\s*[^\s,;\"']+"#,
            options: [.caseInsensitive]
        ) {
            text = secretRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: "$1=[redacted]"
            )
        }

        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "ok" }
        if text.count > 64 {
            return String(text.prefix(64))
        }
        return text
    }

    private static func sanitizeCategory(_ raw: String) -> String {
        switch raw.lowercased() {
        case "network", "playback", "subtitle", "cache":
            return raw.lowercased()
        default:
            return "network"
        }
    }

    private static func looksLikeDynamicIdentifier(_ segment: String) -> Bool {
        if segment.allSatisfy(\.isNumber) && !segment.isEmpty {
            return true
        }
        // UUID format
        if UUID(uuidString: segment) != nil {
            return true
        }
        // Hex or long opaque alphanumeric IDs (>= 12 chars)
        if segment.count >= 12 {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
            if segment.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
                return true
            }
        }
        return false
    }

    private func logger(for category: String) -> Logger {
        switch category {
        case "playback": return playbackLogger
        case "subtitle": return subtitleLogger
        case "cache": return cacheLogger
        default: return networkLogger
        }
    }
}
