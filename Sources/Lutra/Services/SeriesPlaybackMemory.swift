import CryptoKit
import Foundation

// MARK: - Per-Profile & Per-Series Persistent Playback & Intro/Outro Skip Memory
// Strictly isolated by `profileID` so multi-server numeric SeriesIds never collide or inherit unowned legacy data.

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

    // v2 introduces profileID isolation; unowned v1 entries are intentionally NOT auto-inherited.
    private nonisolated static let storageKey = "lutra_series_playback_memory_v2"
    private static let maxStoredEntries = 360

    @Published private(set) var profiles: [String: SeriesPlaybackProfile] = [:]
    private let defaults: UserDefaults
    private var persistTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: SeriesPlaybackProfile].self, from: data) {
            self.profiles = decoded
        }
    }

    nonisolated static func scopeDigest(for profileID: String) -> String {
        SHA256.hash(data: Data(profileID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func compositeKey(seriesId: String, profileID: String) -> String {
        "\(scopeDigest(for: profileID))::\(seriesId)"
    }

    func profile(for seriesId: String?, profileID: String?) -> SeriesPlaybackProfile? {
        guard let seriesId, !seriesId.isEmpty,
              let profileID, !profileID.isEmpty else {
            return nil
        }
        return profiles[Self.compositeKey(seriesId: seriesId, profileID: profileID)]
    }

    func update(for seriesId: String?, profileID: String?, mutate: (inout SeriesPlaybackProfile) -> Void) {
        guard let seriesId, !seriesId.isEmpty,
              let profileID, !profileID.isEmpty else {
            return
        }
        let key = Self.compositeKey(seriesId: seriesId, profileID: profileID)
        var entry = profiles[key] ?? SeriesPlaybackProfile()
        mutate(&entry)
        entry.updatedAt = Date()
        profiles[key] = entry
        if profiles.count > Self.maxStoredEntries {
            let sortedKeys = profiles.sorted { $0.value.updatedAt > $1.value.updatedAt }.map(\.key)
            let keep = Set(sortedKeys.prefix(Self.maxStoredEntries))
            profiles = profiles.filter { keep.contains($0.key) }
        }
        schedulePersist()
    }

    func clearProfiles(forProfileID profileID: String) {
        guard !profileID.isEmpty else { return }
        let prefix = "\(Self.scopeDigest(for: profileID))::"
        let beforeCount = profiles.count
        profiles = profiles.filter { !$0.key.hasPrefix(prefix) }
        if profiles.count != beforeCount {
            persistNow()
        }
    }

    func persistNow() {
        persistTask?.cancel()
        persistTask = nil
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private func schedulePersist() {
        persistTask?.cancel()
        let snapshot = profiles
        let key = Self.storageKey
        let targetDefaults = self.defaults
        persistTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(snapshot) {
                targetDefaults.set(data, forKey: key)
            }
        }
    }
}
