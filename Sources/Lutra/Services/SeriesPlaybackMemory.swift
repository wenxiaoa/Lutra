import Foundation

// MARK: - Per-Account, Per-Series Persistent Playback & Intro/Outro Skip Memory
// Scoped strictly by stable `profileId` so switching Emby accounts never leaks series preferences
// or inherits unowned legacy data by numeric `SeriesId`.

struct SeriesPlaybackProfile: Codable, Equatable, Sendable {
    var preferredSpeed: Double?
    var preferredAudioLang: String?
    var preferredSubLang: String?
    var isSubDisabled: Bool?
    var subtitleDelaySeconds: Double?
    var customIntroEndSeconds: Double?
    var customOutroLeadSeconds: Double?
    var autoSkipIntro: Bool?
    var preferredVideoSpecSignature: String?
    var updatedAt: Date = Date()
}

@MainActor
final class SeriesPlaybackMemoryStore: ObservableObject {
    static let shared = SeriesPlaybackMemoryStore()

    private static let keyPrefix = "lutra_series_playback_memory_v2_"
    private static let maxStoredSeries = 240

    @Published private(set) var profiles: [String: SeriesPlaybackProfile] = [:]
    private(set) var activeProfileId: String?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func storageKey(for profileId: String) -> String {
        let encoded = Data(profileId.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return "\(keyPrefix)\(encoded)"
    }

    func switchProfile(to profileId: String?) {
        let normalized = profileId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized != activeProfileId else { return }
        activeProfileId = (normalized?.isEmpty == false) ? normalized : nil
        loadCurrentProfile()
    }

    func deleteData(for profileId: String) {
        defaults.removeObject(forKey: Self.storageKey(for: profileId))
        if activeProfileId == profileId {
            profiles = [:]
        }
    }

    func profile(for seriesId: String?) -> SeriesPlaybackProfile? {
        guard activeProfileId != nil, let seriesId, !seriesId.isEmpty else { return nil }
        return profiles[seriesId]
    }

    func update(for seriesId: String?, mutate: (inout SeriesPlaybackProfile) -> Void) {
        guard activeProfileId != nil, let seriesId, !seriesId.isEmpty else { return }
        var entry = profiles[seriesId] ?? SeriesPlaybackProfile()
        mutate(&entry)
        entry.updatedAt = Date()
        profiles[seriesId] = entry
        pruneAndPersist()
    }

    private func loadCurrentProfile() {
        guard let pid = activeProfileId else {
            self.profiles = [:]
            return
        }
        if let data = defaults.data(forKey: Self.storageKey(for: pid)),
           let decoded = try? JSONDecoder().decode([String: SeriesPlaybackProfile].self, from: data) {
            self.profiles = decoded
        } else {
            self.profiles = [:]
        }
    }

    private func pruneAndPersist() {
        guard let pid = activeProfileId else { return }
        if profiles.count > Self.maxStoredSeries {
            let sortedKeys = profiles.sorted { $0.value.updatedAt > $1.value.updatedAt }.map(\.key)
            let keep = Set(sortedKeys.prefix(Self.maxStoredSeries))
            profiles = profiles.filter { keep.contains($0.key) }
        }
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: Self.storageKey(for: pid))
        }
    }
}
