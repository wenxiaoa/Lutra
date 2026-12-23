import Foundation

// MARK: - Per-Series Persistent Playback & Intro/Outro Skip Memory
// Remembers user-chosen playback speed, audio/subtitle language preferences, subtitle sync delay,
// and custom intro/outro skip timings across sessions for each TV series (`SeriesId`).

struct SeriesPlaybackProfile: Codable, Equatable {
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

    private nonisolated static let storageKey = "lutra_series_playback_memory_v1"
    private static let maxStoredSeries = 240

    @Published private(set) var profiles: [String: SeriesPlaybackProfile] = [:]
    private var persistTask: Task<Void, Never>?

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: SeriesPlaybackProfile].self, from: data) {
            self.profiles = decoded
        }
    }

    func profile(for seriesId: String?) -> SeriesPlaybackProfile? {
        guard let seriesId, !seriesId.isEmpty else { return nil }
        return profiles[seriesId]
    }

    func update(for seriesId: String?, mutate: (inout SeriesPlaybackProfile) -> Void) {
        guard let seriesId, !seriesId.isEmpty else { return }
        var entry = profiles[seriesId] ?? SeriesPlaybackProfile()
        mutate(&entry)
        entry.updatedAt = Date()
        profiles[seriesId] = entry
        if profiles.count > Self.maxStoredSeries {
            let sortedKeys = profiles.sorted { $0.value.updatedAt > $1.value.updatedAt }.map(\.key)
            let keep = Set(sortedKeys.prefix(Self.maxStoredSeries))
            profiles = profiles.filter { keep.contains($0.key) }
        }
        schedulePersist()
    }

    private func schedulePersist() {
        persistTask?.cancel()
        let snapshot = profiles
        let key = Self.storageKey
        persistTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }
}
