import Foundation
import SwiftUI
import CFNetwork

// MARK: - Resolved Stream Descriptor

struct ResolvedPlaybackStream {
    let url: URL
    let headers: [String: String]
    let playSessionId: String?
    let mediaSource: EmbyMediaSource?
    let allMediaSources: [EmbyMediaSource]
    let modeDescription: String // e.g. "原画直连 Direct Play"
    let isHLS: Bool
    let proxyURL: String?       // Auto-detected macOS system HTTP proxy if applicable
}

enum PlayerEnginePreference: String, CaseIterable, Identifiable {
    case universalMetal = "mpv"
    case nativeAVKit = "avkit"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .universalMetal: return "全格式硬解引擎（支持 MKV / 杜比视界 / ASS 字幕）"
        case .nativeAVKit: return "Apple 原生 AVPlayer（适合 MP4 / 支持系统画中画与隔空播放）"
        }
    }
}

// MARK: - Emby / Terminus Service

@MainActor
final class EmbyService: ObservableObject {
    // Active connection state
    @Published var serverURL: String = ""
    @Published var apiPrefix: String = "/emby"
    @Published var serverName: String = "Emby"
    @Published var username: String = ""
    @Published var accessToken: String = ""
    @Published var userId: String = ""

    // Saved server profiles (with Terminus backup lines)
    @Published var savedServers: [SavedServerProfile] = []
    @Published var activeProfileId: String?

    // Home & Library state
    @Published var libraries: [EmbyItem] = []
    @Published var resumeItems: [EmbyItem] = []
    @Published var nextUpItems: [EmbyItem] = []
    @Published var latestMovies: [EmbyItem] = []
    @Published var latestShows: [EmbyItem] = []
    @Published var librarySections: [(library: EmbyItem, items: [EmbyItem])] = []

    @Published var isLoadingHome = false
    @Published var isAuthenticating = false
    @Published var errorMessage: String?

    // Zero-latency local playback progress cache + library/favorites customization revision counters
    @Published var localPlaybackSnapshots: [String: (seconds: Double, duration: Double, updatedAt: Date)] = [:]
    @Published var libraryPrefsRevision: Int = 0
    @Published var favoritesRevision: Int = 0
    @Published var cachedFavoriteItems: [EmbyItem] = []

    // Authoritative cross-view UserData overlay sets (fixes CDN-cached /Items/Latest & /Items list endpoints returning zeroed UserData)
    @Published private(set) var favoriteItemIds: Set<String> = []
    @Published private(set) var playedItemIds: Set<String> = []
    private var explicitlyUnfavoritedIds: Set<String> = []
    private var explicitlyUnplayedIds: Set<String> = []
    private var verifiedUserDataIds: Set<String> = []
    private var inFlightUserDataProbeIds: Set<String> = []
    private var movieDetailMemoryCache: [String: EmbyItem] = [:]
    private var franchiseCollectionCache: [String: (title: String, items: [EmbyItem])] = [:]

    // Graceful Cmd+Q termination hook for active playback session
    struct ActivePlaybackSessionHook {
        let item: EmbyItem
        let mediaSourceId: String?
        let playSessionId: String?
        let hasReportedStart: () -> Bool
        let currentPositionProvider: () -> (seconds: Double, duration: Double)
        let engineShutdown: () -> Void
    }
    var activeSessionHook: ActivePlaybackSessionHook?

    // Preferences
    @Published var enginePreference: PlayerEnginePreference {
        didSet { UserDefaults.standard.set(enginePreference.rawValue, forKey: "emby_engine_pref") }
    }

    let deviceId: String
    private let session: URLSession

    private let standardItemFields = "Overview,OriginalTitle,ProviderIds,Chapters,PrimaryImageAspectRatio,MediaSources,MediaStreams,Genres,CommunityRating,OfficialRating,ProductionYear,DateCreated,PremiereDate,Taglines,BackdropImageTags,ParentBackdropImageTags,ParentLogoImageTag,SeriesPrimaryImageTag"

    var isLoggedIn: Bool {
        !accessToken.isEmpty && !userId.isEmpty && !serverURL.isEmpty
    }

    var activeProfile: SavedServerProfile? {
        guard let id = activeProfileId else { return nil }
        return savedServers.first(where: { $0.id == id })
    }

    init() {
        Self.migrateLegacyDefaultsIfNeeded()

        if let savedDevice = UserDefaults.standard.string(forKey: "emby_device_id"), !savedDevice.isEmpty {
            self.deviceId = savedDevice
        } else {
            let newId = UUID().uuidString.lowercased()
            UserDefaults.standard.set(newId, forKey: "emby_device_id")
            self.deviceId = newId
        }

        self.enginePreference = PlayerEnginePreference(rawValue: UserDefaults.standard.string(forKey: "emby_engine_pref") ?? "") ?? .universalMetal

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 25
        config.httpMaximumConnectionsPerHost = 4 // Gentle request rate for Terminus firewall protection
        config.httpAdditionalHeaders = [
            "User-Agent": "CineTV/1.0 (Macintosh; arm64)"
        ]
        self.session = URLSession(configuration: config)

        loadSavedProfiles()
    }

    // MARK: - Profile Persistence & Backup Line Management

    private static func migrateLegacyDefaultsIfNeeded() {
        let current = UserDefaults.standard
        guard !current.bool(forKey: "lutra_migrated_v1") else { return }
        if let legacy = UserDefaults(suiteName: "com.local.embytv.mac") {
            for (key, value) in legacy.dictionaryRepresentation() where key.hasPrefix("emby_") {
                if current.object(forKey: key) == nil {
                    current.set(value, forKey: key)
                }
            }
        }
        current.set(true, forKey: "lutra_migrated_v1")
    }

    private func loadSavedProfiles() {
        var didMigratePlaintextTokens = false
        if let data = UserDefaults.standard.data(forKey: "emby_saved_profiles_v1"),
           var decoded = try? JSONDecoder().decode([SavedServerProfile].self, from: data) {
            for idx in decoded.indices {
                let pid = decoded[idx].id
                if let kcToken = KeychainStore.readToken(for: pid), !kcToken.isEmpty {
                    if !decoded[idx].accessToken.isEmpty {
                        didMigratePlaintextTokens = true
                    }
                    decoded[idx].accessToken = kcToken
                } else if !decoded[idx].accessToken.isEmpty {
                    // One-time silent migration from plaintext UserDefaults plist -> macOS Keychain
                    if KeychainStore.saveToken(decoded[idx].accessToken, for: pid) {
                        didMigratePlaintextTokens = true
                    }
                }
            }
            self.savedServers = decoded
        }

        if didMigratePlaintextTokens {
            persistProfiles()
        }

        let lastActiveId = UserDefaults.standard.string(forKey: "emby_active_profile_id")
        if let id = lastActiveId, let prof = savedServers.first(where: { $0.id == id }) {
            applyProfile(prof)
        } else if let first = savedServers.first {
            applyProfile(first)
        }
    }

    private func persistProfiles() {
        var scrubbedForDefaults: [SavedServerProfile] = []
        scrubbedForDefaults.reserveCapacity(savedServers.count)

        for prof in savedServers {
            var copy = prof
            if !prof.accessToken.isEmpty {
                if KeychainStore.saveToken(prof.accessToken, for: prof.id) {
                    copy.accessToken = "" // Scrub plaintext token before writing UserDefaults plist
                }
            } else if KeychainStore.readToken(for: prof.id) != nil {
                copy.accessToken = ""
            }
            scrubbedForDefaults.append(copy)
        }

        if let data = try? JSONEncoder().encode(scrubbedForDefaults) {
            UserDefaults.standard.set(data, forKey: "emby_saved_profiles_v1")
        }
        UserDefaults.standard.set(activeProfileId, forKey: "emby_active_profile_id")
    }

    func applyProfile(_ profile: SavedServerProfile) {
        let resolvedToken = !profile.accessToken.isEmpty
            ? profile.accessToken
            : (KeychainStore.readToken(for: profile.id) ?? "")
        self.activeProfileId = profile.id
        self.serverURL = profile.activeURL
        self.apiPrefix = profile.apiPrefix
        self.serverName = profile.name
        self.userId = profile.userId
        self.username = profile.username
        self.accessToken = resolvedToken
        if let idx = savedServers.firstIndex(where: { $0.id == profile.id }), savedServers[idx].accessToken != resolvedToken {
            savedServers[idx].accessToken = resolvedToken
        }
        explicitlyUnfavoritedIds.removeAll()
        explicitlyUnplayedIds.removeAll()
        verifiedUserDataIds.removeAll()
        inFlightUserDataProbeIds.removeAll()
        movieDetailMemoryCache.removeAll()
        franchiseCollectionCache.removeAll()
        loadKnownUserDataSets(for: profile.id)
        persistProfiles()
        loadCachedHomeSnapshot(for: profile.id)
    }

    // MARK: - Per-Profile Known Played & Favorite State Overlay Persistence

    private static func favoriteIdsStorageKey(for profileId: String) -> String {
        "emby_known_fav_ids_v1_\(profileId)"
    }

    private static func playedIdsStorageKey(for profileId: String) -> String {
        "emby_known_played_ids_v1_\(profileId)"
    }

    private func loadKnownUserDataSets(for profileId: String) {
        let favArr = UserDefaults.standard.stringArray(forKey: Self.favoriteIdsStorageKey(for: profileId)) ?? []
        let playedArr = UserDefaults.standard.stringArray(forKey: Self.playedIdsStorageKey(for: profileId)) ?? []
        self.favoriteItemIds = Set(favArr)
        self.playedItemIds = Set(playedArr)
    }

    private func persistKnownUserDataSets() {
        guard let pid = activeProfileId, !pid.isEmpty else { return }
        UserDefaults.standard.set(Array(favoriteItemIds), forKey: Self.favoriteIdsStorageKey(for: pid))
        UserDefaults.standard.set(Array(playedItemIds), forKey: Self.playedIdsStorageKey(for: pid))
    }

    private static func deleteKnownUserDataSets(for profileId: String) {
        UserDefaults.standard.removeObject(forKey: favoriteIdsStorageKey(for: profileId))
        UserDefaults.standard.removeObject(forKey: playedIdsStorageKey(for: profileId))
    }

    func isEffectivelyPlayed(_ item: EmbyItem) -> Bool {
        if let snap = localPlaybackSnapshots[item.Id],
           Date().timeIntervalSince(snap.updatedAt) <= 25 {
            return item.withLocalPosition(seconds: snap.seconds, knownDurationSeconds: snap.duration).isPlayed
        }
        if playedItemIds.contains(item.Id) { return true }
        if explicitlyUnplayedIds.contains(item.Id) { return false }
        return item.isPlayed
    }

    func isEffectivelyFavorite(_ item: EmbyItem) -> Bool {
        if favoriteItemIds.contains(item.Id) { return true }
        if explicitlyUnfavoritedIds.contains(item.Id) { return false }
        return item.isFavorite
    }

    func hasVerifiedUserData(for itemId: String) -> Bool {
        verifiedUserDataIds.contains(itemId)
    }

    func overlayLiveUserData(on item: EmbyItem) -> EmbyItem {
        var result = item
        if let snap = localPlaybackSnapshots[item.Id],
           Date().timeIntervalSince(snap.updatedAt) <= 25 {
            result = result.withLocalPosition(seconds: snap.seconds, knownDurationSeconds: snap.duration)
        }
        let effPlayed = isEffectivelyPlayed(result)
        let effFav = isEffectivelyFavorite(result)
        if result.UserData?.Played != effPlayed || result.UserData?.IsFavorite != effFav {
            var ud = result.UserData ?? EmbyUserData()
            ud.Played = effPlayed
            ud.IsFavorite = effFav
            if effPlayed {
                ud.PlaybackPositionTicks = 0
                ud.PlayedPercentage = 100
            }
            result.UserData = ud
        }
        return result
    }

    private func harvestPositiveUserData(from items: [EmbyItem]) {
        var didChange = false
        for item in items {
            if item.UserData?.IsFavorite == true && !explicitlyUnfavoritedIds.contains(item.Id) {
                if favoriteItemIds.insert(item.Id).inserted {
                    didChange = true
                }
            }
            if item.UserData?.Played == true && !explicitlyUnplayedIds.contains(item.Id) {
                if playedItemIds.insert(item.Id).inserted {
                    didChange = true
                }
            }
        }
        if didChange {
            persistKnownUserDataSets()
        }
    }

    private func applyAuthoritativeItemUserData(_ item: EmbyItem) {
        verifiedUserDataIds.insert(item.Id)
        var didChange = false

        let hasRecentLocalSnap: Bool = {
            guard let snap = localPlaybackSnapshots[item.Id] else { return false }
            return Date().timeIntervalSince(snap.updatedAt) <= 25
        }()

        if !hasRecentLocalSnap {
            if item.UserData?.Played == true {
                explicitlyUnplayedIds.remove(item.Id)
                if playedItemIds.insert(item.Id).inserted { didChange = true }
            } else {
                explicitlyUnplayedIds.insert(item.Id)
                if playedItemIds.remove(item.Id) != nil { didChange = true }
            }
        }

        if item.UserData?.IsFavorite == true {
            explicitlyUnfavoritedIds.remove(item.Id)
            if favoriteItemIds.insert(item.Id).inserted { didChange = true }
        } else {
            explicitlyUnfavoritedIds.insert(item.Id)
            if favoriteItemIds.remove(item.Id) != nil { didChange = true }
        }

        if didChange {
            persistKnownUserDataSets()
            propagateUserDataIntoLoadedCollections(for: item.Id)
        }
    }

    private func propagateUserDataIntoLoadedCollections(for itemId: String) {
        var touchedHome = false

        for idx in resumeItems.indices where resumeItems[idx].Id == itemId {
            resumeItems[idx] = overlayLiveUserData(on: resumeItems[idx])
            touchedHome = true
        }
        for idx in nextUpItems.indices where nextUpItems[idx].Id == itemId {
            nextUpItems[idx] = overlayLiveUserData(on: nextUpItems[idx])
            touchedHome = true
        }
        for idx in latestMovies.indices where latestMovies[idx].Id == itemId {
            latestMovies[idx] = overlayLiveUserData(on: latestMovies[idx])
            touchedHome = true
        }
        for idx in latestShows.indices where latestShows[idx].Id == itemId {
            latestShows[idx] = overlayLiveUserData(on: latestShows[idx])
            touchedHome = true
        }
        for sIdx in librarySections.indices {
            var updatedItems = librarySections[sIdx].items
            var sectionModified = false
            for iIdx in updatedItems.indices where updatedItems[iIdx].Id == itemId {
                updatedItems[iIdx] = overlayLiveUserData(on: updatedItems[iIdx])
                sectionModified = true
            }
            if sectionModified {
                librarySections[sIdx].items = updatedItems
                touchedHome = true
            }
        }
        for idx in cachedFavoriteItems.indices where cachedFavoriteItems[idx].Id == itemId {
            cachedFavoriteItems[idx] = overlayLiveUserData(on: cachedFavoriteItems[idx])
        }

        if touchedHome, let pid = activeProfileId {
            persistCurrentHomeSnapshot(for: pid)
        }
    }

    /// Lightweight metadata-only UserData verification for a single item (never opens PlaybackInfo or media streams).
    /// Memoized per session so each item is probed at most once on card hover or Home favorite intersection.
    func probeItemUserDataIfNeeded(itemId: String) async {
        guard isLoggedIn,
              !itemId.isEmpty,
              !verifiedUserDataIds.contains(itemId),
              !inFlightUserDataProbeIds.contains(itemId),
              let url = endpointURL("/Users/\(userId)/Items/\(itemId)") else {
            return
        }
        inFlightUserDataProbeIds.insert(itemId)
        defer { inFlightUserDataProbeIds.remove(itemId) }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, res) = try? await session.data(for: req),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(EmbyItem.self, from: data) else {
            return
        }
        applyAuthoritativeItemUserData(decoded)
    }

    // MARK: - Local SWR Home Snapshot Cache (< 15ms Cold Launch)

    private static func homeSnapshotFileURL(for profileId: String) -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let cacheDir = appSupport.appendingPathComponent("Lutra/HomeCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let safeFileName = Data(profileId.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return cacheDir.appendingPathComponent("home_\(safeFileName).json")
    }

    private func loadCachedHomeSnapshot(for profileId: String) {
        guard let url = Self.homeSnapshotFileURL(for: profileId),
              let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(HomeSnapshotCache.self, from: data) else {
            return
        }
        let hiddenResume = loadHiddenResumeIds()
        let hiddenLibs = loadHiddenLibraryIds()
        let orderedViews = sortLibrariesByUserOrder(cached.libraries)
        self.libraries = orderedViews
        self.resumeItems = cached.resumeItems
            .filter { !hiddenResume.contains($0.Id) }
            .map { overlayLiveUserData(on: $0) }
        self.nextUpItems = cached.nextUpItems
            .filter { !hiddenResume.contains($0.Id) }
            .map { overlayLiveUserData(on: $0) }
        self.latestMovies = cached.latestMovies.map { overlayLiveUserData(on: $0) }
        self.latestShows = cached.latestShows.map { overlayLiveUserData(on: $0) }
        var sections = cached.sections
            .filter { !hiddenLibs.contains($0.library.Id) }
            .map { (library: $0.library, items: $0.items.map { self.overlayLiveUserData(on: $0) }) }
        let orderedIds = loadOrderedLibraryIds()
        if !orderedIds.isEmpty {
            var rank: [String: Int] = [:]
            for (i, id) in orderedIds.enumerated() { rank[id] = i }
            sections.sort { (rank[$0.library.Id] ?? 999) < (rank[$1.library.Id] ?? 999) }
        }
        self.librarySections = sections
    }

    private func persistCurrentHomeSnapshot(for profileId: String) {
        guard let url = Self.homeSnapshotFileURL(for: profileId) else { return }
        let snapshot = HomeSnapshotCache(
            libraries: libraries,
            resumeItems: resumeItems,
            nextUpItems: nextUpItems,
            latestMovies: latestMovies,
            latestShows: latestShows,
            sections: librarySections.map { CachedLibraryShelf(library: $0.library, items: $0.items) },
            savedAt: Date()
        )
        Task.detached(priority: .utility) {
            if let encoded = try? JSONEncoder().encode(snapshot) {
                try? encoded.write(to: url, options: .atomic)
            }
        }
    }

    private static func deleteCachedHomeSnapshot(for profileId: String) {
        guard let url = Self.homeSnapshotFileURL(for: profileId) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Graceful App Termination Flush (Cmd + Q Safe Progress Sync)

    func flushActivePlaybackBeforeTermination() async {
        guard let hook = activeSessionHook else { return }
        activeSessionHook = nil

        let (finalPos, knownDur) = hook.currentPositionProvider()
        if finalPos > 2 {
            recordLocalPlaybackProgress(item: hook.item, seconds: finalPos, knownDuration: knownDur)
            if let pid = activeProfileId, let url = Self.homeSnapshotFileURL(for: pid) {
                let snapshot = HomeSnapshotCache(
                    libraries: libraries,
                    resumeItems: resumeItems,
                    nextUpItems: nextUpItems,
                    latestMovies: latestMovies,
                    latestShows: latestShows,
                    sections: librarySections.map { CachedLibraryShelf(library: $0.library, items: $0.items) },
                    savedAt: Date()
                )
                if let encoded = try? JSONEncoder().encode(snapshot) {
                    try? encoded.write(to: url, options: .atomic)
                }
            }
        }

        let didStart = hook.hasReportedStart()
        hook.engineShutdown()

        guard didStart else { return }
        let stopTicks = Int64(max(finalPos, 0) * 10_000_000)

        // Race network Stopped report against a 1.1s deadline so Cmd+Q never hangs on dead network
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor [weak self] in
                await self?.reportPlaybackStopped(
                    itemId: hook.item.Id,
                    mediaSourceId: hook.mediaSourceId,
                    playSessionId: hook.playSessionId,
                    positionTicks: stopTicks
                )
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_100_000_000)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// Switch between primary and backup lines without re-authenticating or pinging multiple servers at once
    func switchLine(to lineURL: String) async {
        let normalized = Self.normalizeServerURL(lineURL)
        guard !normalized.isEmpty else { return }
        self.serverURL = normalized
        if let idx = savedServers.firstIndex(where: { $0.id == activeProfileId }) {
            savedServers[idx].activeURL = normalized
            savedServers[idx].lastConnectedAt = Date()
            persistProfiles()
        }
        await fetchHomeContent(force: true)
    }

    func addBackupLine(_ rawLine: String) {
        let normalized = Self.normalizeServerURL(rawLine)
        guard !normalized.isEmpty,
              let idx = savedServers.firstIndex(where: { $0.id == activeProfileId }) else { return }
        if !savedServers[idx].allLines.contains(normalized) {
            savedServers[idx].backupURLs.append(normalized)
            persistProfiles()
        }
    }

    func removeBackupLine(_ line: String) {
        guard let idx = savedServers.firstIndex(where: { $0.id == activeProfileId }) else { return }
        savedServers[idx].backupURLs.removeAll { $0 == line }
        if savedServers[idx].activeURL == line {
            savedServers[idx].activeURL = savedServers[idx].primaryURL
            self.serverURL = savedServers[idx].primaryURL
        }
        persistProfiles()
    }

    func updateServerDisplayName(_ rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = savedServers.firstIndex(where: { $0.id == activeProfileId }) else { return }
        savedServers[idx].name = trimmed
        self.serverName = trimmed
        persistProfiles()
    }

    private var hiddenResumeStorageKey: String {
        "emby_hidden_resume_\(activeProfileId ?? "default")"
    }

    private func loadHiddenResumeIds() -> Set<String> {
        let arr = UserDefaults.standard.stringArray(forKey: hiddenResumeStorageKey) ?? []
        return Set(arr)
    }

    private func markHiddenFromResume(_ itemId: String) {
        var current = loadHiddenResumeIds()
        current.insert(itemId)
        UserDefaults.standard.set(Array(current), forKey: hiddenResumeStorageKey)
    }

    private func unmarkHiddenFromResume(_ itemId: String) {
        var current = loadHiddenResumeIds()
        if current.remove(itemId) != nil {
            UserDefaults.standard.set(Array(current), forKey: hiddenResumeStorageKey)
        }
    }

    // MARK: - Library Visibility & Ordering Customization (Per Server Profile)

    private var hiddenLibrariesKey: String {
        "emby_hidden_libs_\(activeProfileId ?? "default")"
    }

    private var orderedLibrariesKey: String {
        "emby_ordered_libs_\(activeProfileId ?? "default")"
    }

    func loadHiddenLibraryIds() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: hiddenLibrariesKey) ?? [])
    }

    func loadOrderedLibraryIds() -> [String] {
        UserDefaults.standard.stringArray(forKey: orderedLibrariesKey) ?? []
    }

    func isLibraryHidden(_ libId: String) -> Bool {
        _ = libraryPrefsRevision
        return loadHiddenLibraryIds().contains(libId)
    }

    var orderedAllLibraries: [EmbyItem] {
        _ = libraryPrefsRevision
        return sortLibrariesByUserOrder(libraries)
    }

    var visibleLibraries: [EmbyItem] {
        _ = libraryPrefsRevision
        let hidden = loadHiddenLibraryIds()
        return sortLibrariesByUserOrder(libraries).filter { !hidden.contains($0.Id) }
    }

    private func sortLibrariesByUserOrder(_ input: [EmbyItem]) -> [EmbyItem] {
        let order = loadOrderedLibraryIds()
        guard !order.isEmpty else { return input }
        var rankMap: [String: Int] = [:]
        for (i, id) in order.enumerated() {
            rankMap[id] = i
        }
        return input.enumerated().sorted { lhs, rhs in
            let r1 = rankMap[lhs.element.Id] ?? (10_000 + lhs.offset)
            let r2 = rankMap[rhs.element.Id] ?? (10_000 + rhs.offset)
            return r1 < r2
        }.map(\.element)
    }

    func toggleLibraryVisibility(_ libId: String) {
        var hidden = loadHiddenLibraryIds()
        let becameVisible: Bool
        if hidden.contains(libId) {
            hidden.remove(libId)
            becameVisible = true
        } else {
            hidden.insert(libId)
            becameVisible = false
        }
        UserDefaults.standard.set(Array(hidden), forKey: hiddenLibrariesKey)
        libraryPrefsRevision &+= 1

        if !becameVisible {
            librarySections.removeAll { $0.library.Id == libId }
        } else {
            Task { await fetchHomeContent(force: true) }
        }
    }

    func moveLibrary(libId: String, offset: Int) {
        var ids = orderedAllLibraries.map(\.Id)
        guard let idx = ids.firstIndex(of: libId) else { return }
        let target = min(max(idx + offset, 0), ids.count - 1)
        guard target != idx else { return }
        ids.remove(at: idx)
        ids.insert(libId, at: target)
        UserDefaults.standard.set(ids, forKey: orderedLibrariesKey)
        libraryPrefsRevision &+= 1
        reorderLoadedSections(using: ids)
    }

    func moveLibraryToTop(libId: String) {
        var ids = orderedAllLibraries.map(\.Id)
        guard let idx = ids.firstIndex(of: libId), idx > 0 else { return }
        ids.remove(at: idx)
        ids.insert(libId, at: 0)
        UserDefaults.standard.set(ids, forKey: orderedLibrariesKey)
        libraryPrefsRevision &+= 1
        Task { await fetchHomeContent(force: true) }
    }

    func resetLibraryDisplayPreferences() {
        UserDefaults.standard.removeObject(forKey: hiddenLibrariesKey)
        UserDefaults.standard.removeObject(forKey: orderedLibrariesKey)
        libraryPrefsRevision &+= 1
        Task { await fetchHomeContent(force: true) }
    }

    private func reorderLoadedSections(using orderedIds: [String]) {
        var rank: [String: Int] = [:]
        for (i, id) in orderedIds.enumerated() { rank[id] = i }
        librarySections.sort { (rank[$0.library.Id] ?? 999) < (rank[$1.library.Id] ?? 999) }
    }

    // MARK: - Zero-Latency Local Playback Snapshot Sync

    func recordLocalPlaybackProgress(item: EmbyItem, seconds: Double, knownDuration: Double) {
        guard seconds > 2 else { return }
        unmarkHiddenFromResume(item.Id)
        localPlaybackSnapshots[item.Id] = (seconds: seconds, duration: knownDuration, updatedAt: Date())

        let updatedItem = item.withLocalPosition(seconds: seconds, knownDurationSeconds: knownDuration)
        if updatedItem.isPlayed {
            explicitlyUnplayedIds.remove(item.Id)
            if playedItemIds.insert(item.Id).inserted {
                persistKnownUserDataSets()
            }
            resumeItems.removeAll { $0.Id == item.Id }
            propagateUserDataIntoLoadedCollections(for: item.Id)
        } else {
            explicitlyUnplayedIds.insert(item.Id)
            if playedItemIds.remove(item.Id) != nil {
                persistKnownUserDataSets()
            }
            let liveUpdated = overlayLiveUserData(on: updatedItem)
            if let existingIdx = resumeItems.firstIndex(where: { $0.Id == item.Id }) {
                resumeItems.remove(at: existingIdx)
            }
            resumeItems.insert(liveUpdated, at: 0)
            propagateUserDataIntoLoadedCollections(for: item.Id)
        }
    }

    func overlayFreshLocalProgress(on item: EmbyItem) -> EmbyItem {
        overlayLiveUserData(on: item)
    }

    func deleteServerProfile(_ profile: SavedServerProfile) {
        KeychainStore.deleteToken(for: profile.id)
        Self.deleteCachedHomeSnapshot(for: profile.id)
        Self.deleteKnownUserDataSets(for: profile.id)
        savedServers.removeAll { $0.id == profile.id }
        if activeProfileId == profile.id {
            if let next = savedServers.first {
                applyProfile(next)
                Task { await fetchHomeContent(force: true) }
            } else {
                logout()
            }
        } else {
            persistProfiles()
        }
    }

    func logout() {
        accessToken = ""
        userId = ""
        activeProfileId = nil
        libraries = []
        resumeItems = []
        nextUpItems = []
        latestMovies = []
        latestShows = []
        librarySections = []
        cachedFavoriteItems = []
        favoriteItemIds = []
        playedItemIds = []
        explicitlyUnfavoritedIds = []
        explicitlyUnplayedIds = []
        verifiedUserDataIds = []
        inFlightUserDataProbeIds = []
        movieDetailMemoryCache = [:]
        franchiseCollectionCache = [:]
        UserDefaults.standard.removeObject(forKey: "emby_active_profile_id")
    }

    // MARK: - URL & Headers Construction

    static func normalizeServerURL(_ raw: String) -> String {
        var str = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !str.isEmpty else { return "" }
        if !str.lowercased().hasPrefix("http://") && !str.lowercased().hasPrefix("https://") {
            // Default to https for domain names (like Terminus), http for LAN IPs
            let isLocalIP = str.hasPrefix("192.168.") || str.hasPrefix("10.") || str.hasPrefix("127.") || str.hasPrefix("localhost") || str.hasPrefix("172.")
            str = (isLocalIP ? "http://" : "https://") + str
        }
        while str.hasSuffix("/") {
            str.removeLast()
        }
        if str.lowercased().hasSuffix("/emby") {
            str = String(str.dropLast(5))
        }
        return str
    }

    var cleanBaseURL: String {
        Self.normalizeServerURL(serverURL)
    }

    var clientAuthHeaderValue: String {
        // Avoid "Emby*" substring in Client/User-Agent so CDN WAFs that block official Emby web/desktop clients allow third-party access
        let base = "MediaBrowser Client=\"CineTV\", Device=\"Mac\", DeviceId=\"\(deviceId)\", Version=\"1.0.0\""
        if accessToken.isEmpty {
            return base
        }
        return "\(base), Token=\"\(accessToken)\""
    }

    var standardHeaders: [String: String] {
        var h: [String: String] = [
            "X-Emby-Authorization": clientAuthHeaderValue,
            "Accept": "application/json",
            "User-Agent": "CineTV/1.0 (Macintosh; arm64)"
        ]
        if !accessToken.isEmpty {
            h["X-Emby-Token"] = accessToken
        }
        return h
    }

    /// Minimal stream headers for libmpv/AVPlayer on 302-redirected DirectPlay streams.
    /// Since the initial request URL already carries `api_key=`, omitting `X-Emby-Token` and `X-Emby-Authorization`
    /// prevents libavformat from forwarding sensitive main-server tokens across 302 redirects to third-party CDN storage nodes.
    var redirectSafeStreamHeaders: [String: String] {
        [
            "User-Agent": "CineTV/1.0 (Macintosh; arm64)"
        ]
    }

    nonisolated static func redactSensitiveTokens(in raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        return raw
            .replacingOccurrences(of: "api_key=[^&\\s\"')]+", with: "api_key=[REDACTED]", options: .regularExpression)
            .replacingOccurrences(of: "Token=\"[^\"]+\"", with: "Token=\"[REDACTED]\"", options: .regularExpression)
    }

    private func endpointURL(_ path: String, baseOverride: String? = nil, prefixOverride: String? = nil) -> URL? {
        let base = baseOverride ?? cleanBaseURL
        let prefix = prefixOverride ?? apiPrefix
        guard !base.isEmpty else { return nil }
        if path.hasPrefix("http://") || path.hasPrefix("https://") {
            return URL(string: path)
        }
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        if !prefix.isEmpty && cleanPath.hasPrefix("\(prefix)/") {
            return URL(string: "\(base)\(cleanPath)")
        }
        return URL(string: "\(base)\(prefix)\(cleanPath)")
    }

    private func describeHTTPError(statusCode: Int) -> String {
        switch statusCode {
        case 401:
            return "认证失败（HTTP 401）：请检查用户名与密码是否正确"
        case 403:
            return "访问被拒绝（HTTP 403）：若连接的是 Terminus / 终点站，请确认代理节点非中国大陆/日本/Cloudflare IP，或稍候再试"
        case 404:
            return "接口未找到（HTTP 404）：请检查服务器地址和端口是否正确，或确认未触发防火墙临时限制"
        case 429:
            return "请求受限（HTTP 429 Emby Locked）：登录尝试过多或超出同时观看设备上限，约 30 分钟后自动恢复"
        case 500...599:
            return "服务器暂时繁忙（HTTP \(statusCode)）：可尝试切换备用线路"
        default:
            return "请求失败（HTTP \(statusCode)）"
        }
    }

    // MARK: - Authentication (Auto-detects /emby or root prefix)

    func login(
        server: String,
        displayName: String = "",
        backupLines: [String] = [],
        user: String,
        password: String
    ) async -> Bool {
        isAuthenticating = true
        errorMessage = nil
        defer { isAuthenticating = false }

        let normalizedBase = Self.normalizeServerURL(server)
        guard !normalizedBase.isEmpty else {
            errorMessage = "请输入有效的 Emby 服务器地址"
            return false
        }

        let cleanUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty else {
            errorMessage = "请输入用户名"
            return false
        }

        // Try "/emby" first (standard Emby & Terminus), fallback to "" if 404
        let candidatePrefixes = ["/emby", ""]
        var lastError: String = "无法连接到服务器"

        for prefix in candidatePrefixes {
            guard let authURL = endpointURL("/Users/AuthenticateByName", baseOverride: normalizedBase, prefixOverride: prefix) else {
                continue
            }

            var request = URLRequest(url: authURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("CineTV/1.0 (Macintosh; arm64)", forHTTPHeaderField: "User-Agent")
            request.setValue(
                "MediaBrowser Client=\"CineTV\", Device=\"Mac\", DeviceId=\"\(deviceId)\", Version=\"1.0.0\"",
                forHTTPHeaderField: "X-Emby-Authorization"
            )

            let payload: [String: String] = [
                "Username": cleanUser,
                "Pw": password
            ]
            request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

            do {
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 404 && prefix == "/emby" {
                        // Try without /emby prefix
                        continue
                    }
                    if !(200...299).contains(http.statusCode) {
                        lastError = describeHTTPError(statusCode: http.statusCode)
                        break
                    }
                }

                let auth = try JSONDecoder().decode(EmbyAuthResponse.self, from: data)

                // Fetch server friendly name if available (non-blocking fallback)
                var resolvedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                if resolvedName.isEmpty {
                    if let info = await fetchPublicInfo(base: normalizedBase, prefix: prefix),
                       let sName = info.ServerName, !sName.isEmpty {
                        resolvedName = sName
                    } else {
                        resolvedName = URL(string: normalizedBase)?.host ?? "Emby 媒体库"
                    }
                }

                let normalizedBackups = backupLines
                    .map { Self.normalizeServerURL($0) }
                    .filter { !$0.isEmpty && $0 != normalizedBase }

                let profileId = "\(normalizedBase)|\(auth.User.Id)"
                let profile = SavedServerProfile(
                    id: profileId,
                    name: resolvedName,
                    primaryURL: normalizedBase,
                    backupURLs: normalizedBackups,
                    activeURL: normalizedBase,
                    apiPrefix: prefix,
                    userId: auth.User.Id,
                    username: auth.User.Name,
                    accessToken: auth.AccessToken,
                    lastConnectedAt: Date()
                )

                if let existingIdx = savedServers.firstIndex(where: { $0.id == profileId }) {
                    var mergedBackups = savedServers[existingIdx].backupURLs
                    for b in normalizedBackups where !mergedBackups.contains(b) {
                        mergedBackups.append(b)
                    }
                    var updated = profile
                    updated.backupURLs = mergedBackups
                    savedServers[existingIdx] = updated
                    applyProfile(updated)
                } else {
                    savedServers.insert(profile, at: 0)
                    applyProfile(profile)
                }

                await fetchHomeContent(force: true)
                return true
            } catch {
                let cleanDesc = Self.redactSensitiveTokens(in: error.localizedDescription)
                lastError = "网络连接失败：\(cleanDesc)（如使用公益服/海外服，请检查系统代理或节点连接）"
                break
            }
        }

        errorMessage = lastError
        return false
    }

    private func fetchPublicInfo(base: String, prefix: String) async -> EmbyPublicSystemInfo? {
        guard let url = endpointURL("/System/Info/Public", baseOverride: base, prefixOverride: prefix) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue("CineTV/1.0 (Macintosh; arm64)", forHTTPHeaderField: "User-Agent")
        guard let (data, res) = try? await session.data(for: req),
              let http = res as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        return try? JSONDecoder().decode(EmbyPublicSystemInfo.self, from: data)
    }

    // MARK: - Home Content (Watch Now + Libraries, Direct On-Demand Mode)

    func fetchHomeContent(force: Bool = false) async {
        guard isLoggedIn else { return }
        if isLoadingHome && !force { return }
        isLoadingHome = true
        errorMessage = nil
        defer { isLoadingHome = false }

        async let viewsTask = fetchViews()
        async let favoritesTask: Void = syncFavoritesRegistryFromServer()
        async let resumeTask = fetchItems(
            path: "/Users/\(userId)/Items/Resume?Limit=16&Recursive=true&MediaTypes=Video&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)"
        )
        async let nextUpTask = fetchItems(
            path: "/Shows/NextUp?UserId=\(userId)&Limit=16&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)"
        )

        let fetchedViews = await viewsTask
        _ = await favoritesTask
        let fetchedResume = await resumeTask
        let fetchedNextUp = await nextUpTask

        let hiddenIds = loadHiddenResumeIds()
        let filteredResume = fetchedResume
            .filter { !hiddenIds.contains($0.Id) }
            .map { overlayFreshLocalProgress(on: $0) }
        let resumeIds = Set(filteredResume.map(\.Id))
        let filteredNextUp = fetchedNextUp
            .filter { !resumeIds.contains($0.Id) && !hiddenIds.contains($0.Id) }
            .map { overlayFreshLocalProgress(on: $0) }

        let orderedViews = sortLibrariesByUserOrder(fetchedViews)
        let hiddenLibs = loadHiddenLibraryIds()
        let enabledViews = orderedViews.filter { !hiddenLibs.contains($0.Id) }

        // Fetch per-library shelves (up to first 12 enabled curated libraries; exclude giant aggregate libraries like "全部电影/全部剧集" if curated ones exist)
        let curatedViews: [EmbyItem] = {
            let nonAggregate = enabledViews.filter { !$0.Name.hasPrefix("全部") }
            return nonAggregate.isEmpty ? enabledViews : nonAggregate
        }()

        let targetLibs = Array(curatedViews.prefix(12))
        var indexedSections: [(Int, EmbyItem, [EmbyItem])] = []
        await withTaskGroup(of: (Int, EmbyItem, [EmbyItem]).self) { group in
            for (index, lib) in targetLibs.enumerated() {
                group.addTask { [weak self] in
                    guard let self else { return (index, lib, []) }
                    let latestInLib = await self.fetchItems(
                        path: "/Users/\(self.userId)/Items/Latest?ParentId=\(lib.Id)&Limit=16&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(self.standardItemFields)"
                    )
                    return (index, lib, latestInLib)
                }
            }
            for await entry in group where !entry.2.isEmpty {
                indexedSections.append(entry)
            }
        }
        let sections = indexedSections
            .sorted { $0.0 < $1.0 }
            .map { (library: $0.1, items: $0.2.map { self.overlayLiveUserData(on: $0) }) }

        // Populate Hero Showcase pools from movie & series sections BEFORE publishing Home state so Hero never flashes Resume items!
        let movieSectionItems = sections
            .filter { ($0.library.CollectionType ?? "").lowercased() == "movies" }
            .flatMap(\.items)
            .filter { $0.isMovie || !$0.isEpisode }
        let showSectionItems = sections
            .filter { ($0.library.CollectionType ?? "").lowercased() == "tvshows" }
            .flatMap(\.items)
            .filter { $0.isSeries || !$0.isEpisode }

        let resolvedMovies: [EmbyItem]
        let resolvedShows: [EmbyItem]
        if !movieSectionItems.isEmpty || !showSectionItems.isEmpty {
            resolvedMovies = Array(movieSectionItems.prefix(16))
            resolvedShows = Array(showSectionItems.prefix(16))
        } else {
            async let moviesTask = fetchItems(
                path: "/Users/\(userId)/Items/Latest?Limit=20&IncludeItemTypes=Movie&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)"
            )
            async let showsTask = fetchItems(
                path: "/Users/\(userId)/Items/Latest?Limit=20&IncludeItemTypes=Series&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)"
            )
            resolvedMovies = await moviesTask.filter { !$0.isEpisode }
            resolvedShows = await showsTask.filter { !$0.isEpisode }
        }

        withAnimation(.easeOut(duration: 0.32)) {
            self.libraries = orderedViews
            self.resumeItems = filteredResume.map { overlayLiveUserData(on: $0) }
            self.nextUpItems = filteredNextUp.map { overlayLiveUserData(on: $0) }
            self.librarySections = sections
            self.latestMovies = resolvedMovies.map { overlayLiveUserData(on: $0) }
            self.latestShows = resolvedShows.map { overlayLiveUserData(on: $0) }
        }

        if let pid = activeProfileId {
            persistCurrentHomeSnapshot(for: pid)
        }

        // Gently verify single-item Played status for any favorited items visible on Home shelves
        // (since custom CDN backends strip Played=false even on Filters=IsFavorite & /Items/Latest)
        var homeVisibleIds: [String] = []
        var seenVisible = Set<String>()
        for sec in sections {
            for it in sec.items where seenVisible.insert(it.Id).inserted {
                homeVisibleIds.append(it.Id)
            }
        }
        for it in (resolvedMovies + resolvedShows) where seenVisible.insert(it.Id).inserted {
            homeVisibleIds.append(it.Id)
        }
        let homeFavoriteCandidates = homeVisibleIds
            .filter { favoriteItemIds.contains($0) && !verifiedUserDataIds.contains($0) }
            .prefix(8)

        if !homeFavoriteCandidates.isEmpty {
            Task { @MainActor [weak self] in
                guard let self else { return }
                for id in homeFavoriteCandidates {
                    guard !Task.isCancelled else { break }
                    await self.probeItemUserDataIfNeeded(itemId: id)
                }
            }
        }
    }

    private func syncFavoritesRegistryFromServer() async {
        var comps = URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series,Episode,BoxSet"),
            URLQueryItem(name: "Filters", value: "IsFavorite"),
            URLQueryItem(name: "SortBy", value: "DateCreated,SortName"),
            URLQueryItem(name: "SortOrder", value: "Descending"),
            URLQueryItem(name: "Limit", value: "300"),
            URLQueryItem(name: "EnableImageTypes", value: "Primary,Backdrop,Thumb,Logo"),
            URLQueryItem(name: "Fields", value: standardItemFields)
        ]
        let q = comps.percentEncodedQuery ?? ""
        let outcome = await fetchItemsWithStatus(path: "/Users/\(userId)/Items?\(q)")
        guard outcome.didSucceed else { return }

        let serverFavIds = Set(outcome.items.map(\.Id))
        let effectiveFavs = serverFavIds.subtracting(explicitlyUnfavoritedIds)
        if favoriteItemIds != effectiveFavs {
            favoriteItemIds = effectiveFavs
            persistKnownUserDataSets()
        }
        self.cachedFavoriteItems = outcome.items.map { overlayLiveUserData(on: $0) }
    }

    func fetchViews() async -> [EmbyItem] {
        await fetchItems(path: "/Users/\(userId)/Views")
    }

    // MARK: - Paginated Library Browsing (Never crawls full library!)

    func fetchLibraryPage(
        parentId: String? = nil,
        includeItemTypes: String? = nil,
        personId: String? = nil,
        sortBy: String = "DateCreated,SortName",
        sortOrder: String = "Descending",
        isFavorite: Bool = false,
        watchedFilter: Bool? = nil,
        genre: String? = nil,
        startIndex: Int = 0,
        limit: Int = 36
    ) async -> (items: [EmbyItem], total: Int) {
        var components = URLComponents()
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "SortBy", value: sortBy),
            URLQueryItem(name: "SortOrder", value: sortOrder),
            URLQueryItem(name: "StartIndex", value: "\(startIndex)"),
            URLQueryItem(name: "Limit", value: "\(limit)"),
            URLQueryItem(name: "EnableImageTypes", value: "Primary,Backdrop,Thumb,Logo"),
            URLQueryItem(name: "Fields", value: standardItemFields)
        ]
        if let parentId, !parentId.isEmpty {
            queryItems.append(URLQueryItem(name: "ParentId", value: parentId))
        }
        if let includeItemTypes, !includeItemTypes.isEmpty {
            queryItems.append(URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes))
        }
        if let personId, !personId.isEmpty {
            queryItems.append(URLQueryItem(name: "PersonIds", value: personId))
        }

        var filters: [String] = []
        if isFavorite { filters.append("IsFavorite") }
        if let watchedFilter {
            filters.append(watchedFilter ? "IsPlayed" : "IsUnplayed")
        }
        if !filters.isEmpty {
            queryItems.append(URLQueryItem(name: "Filters", value: filters.joined(separator: ",")))
        }

        if let genre, !genre.isEmpty {
            queryItems.append(URLQueryItem(name: "Genres", value: genre))
        }

        components.queryItems = queryItems
        let query = components.percentEncodedQuery ?? ""
        return await fetchItemsWithCount(path: "/Users/\(userId)/Items?\(query)")
    }

    func fetchGenres(parentId: String?, includeItemTypes: String?) async -> [String] {
        var comps = URLComponents()
        var q: [URLQueryItem] = [
            URLQueryItem(name: "UserId", value: userId),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "Limit", value: "30")
        ]
        if let parentId, !parentId.isEmpty {
            q.append(URLQueryItem(name: "ParentId", value: parentId))
        }
        if let includeItemTypes, !includeItemTypes.isEmpty {
            q.append(URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes))
        }
        comps.queryItems = q
        let query = comps.percentEncodedQuery ?? ""
        let items = await fetchItems(path: "/Genres?\(query)")
        return items.map(\.Name).filter { !$0.isEmpty }
    }

    // MARK: - Item Details, Seasons, Episodes, Similar & Search

    /// Fetches rich item metadata WITHOUT opening any stream (strictly avoids Terminus DetailPreload ban)
    func fetchItemDetail(itemId: String) async -> EmbyItem? {
        guard let url = endpointURL("/Users/\(userId)/Items/\(itemId)") else { return nil }
        var req = URLRequest(url: url)
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        do {
            let (data, res) = try await session.data(for: req)
            if let http = res as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return nil }
            let decoded = try JSONDecoder().decode(EmbyItem.self, from: data)
            applyAuthoritativeItemUserData(decoded)
            let overlaid = overlayLiveUserData(on: decoded)
            movieDetailMemoryCache[overlaid.Id] = overlaid
            return overlaid
        } catch {
            return nil
        }
    }

    func fetchSeasons(seriesId: String) async -> [EmbyItem] {
        await fetchItems(path: "/Shows/\(seriesId)/Seasons?UserId=\(userId)&Fields=Overview,PrimaryImageAspectRatio")
    }

    func fetchEpisodes(seriesId: String, seasonId: String? = nil) async -> [EmbyItem] {
        var path = "/Shows/\(seriesId)/Episodes?UserId=\(userId)&Fields=\(standardItemFields)"
        if let seasonId, !seasonId.isEmpty {
            path += "&SeasonId=\(seasonId)"
        }
        let eps = await fetchItems(path: path)
        return eps.map { overlayFreshLocalProgress(on: $0) }
    }

    func fetchSimilar(itemId: String) async -> [EmbyItem] {
        await fetchItems(
            path: "/Items/\(itemId)/Similar?UserId=\(userId)&Limit=14&Fields=Overview,PrimaryImageAspectRatio,ProductionYear,CommunityRating"
        )
    }

    func fetchCollectionItems(boxSetId: String) async -> [EmbyItem] {
        let path = "/Users/\(userId)/Items?ParentId=\(boxSetId)&SortBy=ProductionYear,PremiereDate,SortName&SortOrder=Ascending&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)"
        let children = await fetchItems(path: path)
        return children.map { overlayLiveUserData(on: $0) }
    }

    // MARK: - Automatic Movie Series / Franchise Collection Discovery (Works With or Without Server BoxSets!)

    /// Resolves all sibling movies belonging to the same film series as `movie` (e.g.《钢铁侠》-> 钢铁侠 1 / 2 / 3),
    /// trying official Emby BoxSet membership first, then smart title-stem + live-action/animation & cast/director verification.
    func fetchMovieSeriesCollection(for movie: EmbyItem) async -> (title: String, items: [EmbyItem])? {
        guard movie.isMovie else { return nil }

        if let cached = franchiseCollectionCache[movie.Id] {
            return (title: cached.title, items: cached.items.map { overlayLiveUserData(on: $0) })
        }

        // Tier 1: Official Emby BoxSet parent (on servers that maintain BoxSet collections)
        let boxCandidates = await fetchItems(
            path: "/Users/\(userId)/Items?Recursive=true&IncludeItemTypes=BoxSet&ItemIds=\(movie.Id)&Limit=5&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)"
        ).filter { $0.itemType == "BoxSet" }

        if let parentBox = boxCandidates.first {
            let children = await fetchCollectionItems(boxSetId: parentBox.Id).filter { $0.isMovie }
            if children.count >= 2 {
                let entry = (title: parentBox.Name, items: children)
                for m in children { franchiseCollectionCache[m.Id] = entry }
                return entry
            }
        }

        // Tier 2: Smart Franchise Stem + Cast/Director & Animation Parity Discovery (for servers without BoxSet items)
        let stems = Self.extractFranchiseStems(from: movie.Name)
        guard !stems.isEmpty else { return nil }

        let seedDetail: EmbyItem
        if movie.Genres != nil || movie.People != nil {
            seedDetail = overlayLiveUserData(on: movie)
        } else if let cachedSeed = movieDetailMemoryCache[movie.Id] {
            seedDetail = overlayLiveUserData(on: cachedSeed)
        } else if let loadedSeed = await fetchItemDetail(itemId: movie.Id) {
            seedDetail = loadedSeed
        } else {
            seedDetail = overlayLiveUserData(on: movie)
        }

        let seedAnimated = Self.isAnimatedMovie(seedDetail)
        let seedPeopleKeys = Self.peopleIdentityKeys(for: seedDetail)

        for stem in stems {
            var comps = URLComponents()
            comps.queryItems = [
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "SearchTerm", value: stem),
                URLQueryItem(name: "IncludeItemTypes", value: "Movie"),
                URLQueryItem(name: "Limit", value: "24"),
                URLQueryItem(name: "EnableImageTypes", value: "Primary,Backdrop,Thumb,Logo"),
                URLQueryItem(name: "Fields", value: "\(standardItemFields),People")
            ]
            let q = comps.percentEncodedQuery ?? ""
            let rawCandidates = await fetchItems(path: "/Users/\(userId)/Items?\(q)").filter(\.isMovie)

            var prelim: [(item: EmbyItem, isNumberedSequel: Bool)] = []
            var seenIds = Set<String>()

            for cand in rawCandidates {
                if cand.Id == seedDetail.Id {
                    if seenIds.insert(cand.Id).inserted {
                        prelim.append((seedDetail, true))
                    }
                    continue
                }
                let check = Self.isValidFranchiseContinuation(candidateName: cand.Name, stem: stem)
                if check.matches, seenIds.insert(cand.Id).inserted {
                    prelim.append((cand, check.isNumberedSequel))
                }
            }

            if !seenIds.contains(seedDetail.Id) {
                prelim.insert((seedDetail, true), at: 0)
            }

            guard prelim.count >= 2 else { continue }

            // Hydrate up to 10 candidate details concurrently so Genres, People & UserData are authoritative
            let cappedPrelim = Array(prelim.prefix(10))
            var hydrated: [(item: EmbyItem, isNumberedSequel: Bool)] = []
            await withTaskGroup(of: (EmbyItem?, Bool).self) { group in
                for entry in cappedPrelim {
                    let cand = entry.item
                    let isNum = entry.isNumberedSequel
                    if cand.Id == seedDetail.Id {
                        hydrated.append((seedDetail, isNum))
                    } else if cand.Genres != nil && cand.People != nil {
                        hydrated.append((overlayLiveUserData(on: cand), isNum))
                    } else if let mem = movieDetailMemoryCache[cand.Id] {
                        hydrated.append((overlayLiveUserData(on: mem), isNum))
                    } else {
                        group.addTask { [weak self] in
                            let det = await self?.fetchItemDetail(itemId: cand.Id)
                            return (det, isNum)
                        }
                    }
                }
                for await (detOpt, isNum) in group {
                    if let det = detOpt {
                        hydrated.append((det, isNum))
                    }
                }
            }

            var verified: [EmbyItem] = []
            let cleanSeedTitle = seedDetail.Name.trimmingCharacters(in: .whitespacesAndNewlines)

            for (det, isNum) in hydrated {
                if det.Id == seedDetail.Id {
                    verified.append(det)
                    continue
                }
                // Live-action movies never mix with animated spin-offs, and vice versa
                if Self.isAnimatedMovie(det) != seedAnimated {
                    continue
                }
                let candPeopleKeys = Self.peopleIdentityKeys(for: det)
                let sharesCastOrDirector = !seedPeopleKeys.isEmpty && !candPeopleKeys.isEmpty && !seedPeopleKeys.isDisjoint(with: candPeopleKeys)
                let isDistinctNumberedSequel = isNum && det.Name.trimmingCharacters(in: .whitespacesAndNewlines) != cleanSeedTitle

                if sharesCastOrDirector || isDistinctNumberedSequel || (seedPeopleKeys.isEmpty && candPeopleKeys.isEmpty) {
                    verified.append(det)
                }
            }

            // Deduplicate multi-version server duplicates sharing identical Name + ProductionYear
            var dedupedByTitleYear: [String: EmbyItem] = [:]
            for m in verified {
                let key = "\(m.Name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())|\(m.ProductionYear ?? 0)"
                if let existing = dedupedByTitleYear[key] {
                    if m.Id == seedDetail.Id {
                        dedupedByTitleYear[key] = m
                    } else if existing.Id != seedDetail.Id, (m.CommunityRating ?? 0) > (existing.CommunityRating ?? 0) {
                        dedupedByTitleYear[key] = m
                    }
                } else {
                    dedupedByTitleYear[key] = m
                }
            }

            let sortedSeries = dedupedByTitleYear.values.sorted { lhs, rhs in
                let y1 = lhs.ProductionYear ?? 9999
                let y2 = rhs.ProductionYear ?? 9999
                if y1 != y2 { return y1 < y2 }
                let d1 = lhs.PremiereDate ?? "9999"
                let d2 = rhs.PremiereDate ?? "9999"
                if d1 != d2 { return d1 < d2 }
                return lhs.Name.localizedStandardCompare(rhs.Name) == .orderedAscending
            }.map { overlayLiveUserData(on: $0) }

            if sortedSeries.count >= 2 {
                let title = "\(stem) · 系列合集"
                let result = (title: title, items: sortedSeries)
                for m in sortedSeries {
                    franchiseCollectionCache[m.Id] = result
                }
                return result
            }
        }

        return nil
    }

    private static func isAnimatedMovie(_ item: EmbyItem) -> Bool {
        (item.Genres ?? []).contains { g in
            g.contains("动画") || g.lowercased() == "animation"
        }
    }

    private static func peopleIdentityKeys(for item: EmbyItem) -> Set<String> {
        var keys = Set<String>()
        for person in (item.People ?? []).prefix(14) {
            if let pid = person.Id, !pid.isEmpty {
                keys.insert("id:\(pid)")
            }
            let trimmed = person.Name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                keys.insert("name:\(trimmed)")
            }
        }
        return keys
    }

    private static func extractFranchiseStems(from rawTitle: String) -> [String] {
        var s = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 2 else { return [] }

        for sep in ["：", ":", " - "] {
            if let range = s.range(of: sep) {
                let prefix = String(s[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if prefix.count >= 2 {
                    s = prefix
                    break
                }
            }
        }

        let partPattern = #"([（(](上|下|中|上篇|下篇|前篇|后篇|终章|完结篇|剧场版|电影版)[)）]|(上篇|下篇|前篇|后篇|终章|完结篇))$"#
        if let stripped = s.replacingOccurrences(of: partPattern, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines) as String?, stripped.count >= 2 {
            s = stripped
        }

        let chapterPattern = #"第[一二三四五六七八九十百0-9]+[部章集篇]$"#
        if let stripped = s.replacingOccurrences(of: chapterPattern, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines) as String?, stripped.count >= 2 {
            s = stripped
        }

        let romanPattern = #"\s+(II|III|IV|V|VI|VII|VIII|IX|X)$"#
        if let stripped = s.replacingOccurrences(of: romanPattern, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines) as String?, stripped.count >= 2 {
            s = stripped
        }

        if let numRange = s.range(of: #"[\s·]*[0-9]{1,2}$"#, options: .regularExpression) {
            let prefix = String(s[..<numRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix.count >= 2 && !prefix.allSatisfy(\.isNumber) {
                s = prefix
            }
        }

        var stems: [String] = []
        if let yuRange = s.range(of: "与") {
            let beforeYu = String(s[..<yuRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if beforeYu.count >= 2 {
                stems.append(beforeYu)
            }
        }
        if s.count >= 2 && !stems.contains(s) {
            stems.append(s)
        }
        return stems
    }

    private static func isValidFranchiseContinuation(candidateName: String, stem: String) -> (matches: Bool, isNumberedSequel: Bool) {
        let trimmed = candidateName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(stem) else { return (false, false) }
        let rem = String(trimmed.dropFirst(stem.count))

        let noiseTokens = ["幕后", "花絮", "特辑", "纪录", "制作", "周年", "重聚", "解说"]
        if noiseTokens.contains(where: { rem.contains($0) }) {
            return (false, false)
        }

        if rem.isEmpty {
            return (true, true)
        }

        let seqPattern = #"^\s*([0-9]{1,2}|II|III|IV|V|VI|VII|VIII|IX|X|第[一二三四五六七八九十0-9]+[部章篇])($|[：:\s（(·\-])"#
        if rem.range(of: seqPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return (true, true)
        }

        let subtitleConnectors = ["：", ":", " - ", "（", "(", "与", "·"]
        if subtitleConnectors.contains(where: { rem.hasPrefix($0) }) {
            return (true, false)
        }

        return (false, false)
    }

    func bifTrickplayURLs(itemId: String, mediaSourceId: String?) -> [URL] {
        var urls: [URL] = []
        for width in [320, 240] {
            var path = "/Videos/\(itemId)/index.bif?Width=\(width)&api_key=\(accessToken)"
            if let msId = mediaSourceId, !msId.isEmpty,
               let encoded = msId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                path += "&MediaSourceId=\(encoded)"
            }
            if let u = endpointURL(path) {
                urls.append(u)
            }
        }
        return urls
    }

    func chapterImageURL(itemId: String, chapterIndex: Int, imageTag: String?, maxWidth: Int = 360) -> URL? {
        guard let tag = imageTag, !tag.isEmpty else { return nil }
        return endpointURL("/Items/\(itemId)/Images/Chapter/\(chapterIndex)?maxWidth=\(maxWidth)&quality=84&tag=\(tag)")
    }

    func search(query: String) async -> [EmbyItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var comps = URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "SearchTerm", value: trimmed),
            URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series,Episode,BoxSet"),
            URLQueryItem(name: "Limit", value: "40"),
            URLQueryItem(name: "EnableImageTypes", value: "Primary,Backdrop,Thumb,Logo"),
            URLQueryItem(name: "Fields", value: standardItemFields)
        ]
        let q = comps.percentEncodedQuery ?? ""
        return await fetchItems(path: "/Users/\(userId)/Items?\(q)")
            .filter { $0.itemType != "CollectionFolder" }
    }

    // MARK: - Favorite & Watched State Actions

    func setPlayed(itemId: String, played: Bool) async -> Bool {
        guard let url = endpointURL("/Users/\(userId)/PlayedItems/\(itemId)") else { return false }

        let previousSnap = localPlaybackSnapshots.removeValue(forKey: itemId)
        let wasInPlayed = playedItemIds.contains(itemId)
        let wasExplicitUnplayed = explicitlyUnplayedIds.contains(itemId)
        let removedResumeItems = played ? resumeItems.filter { $0.Id == itemId } : []

        // Optimistic UI update across Home, Library, Favorites & Detail
        verifiedUserDataIds.insert(itemId)
        if played {
            explicitlyUnplayedIds.remove(itemId)
            playedItemIds.insert(itemId)
            withAnimation(.easeInOut(duration: 0.2)) {
                resumeItems.removeAll { $0.Id == itemId }
            }
        } else {
            playedItemIds.remove(itemId)
            explicitlyUnplayedIds.insert(itemId)
        }
        persistKnownUserDataSets()
        propagateUserDataIntoLoadedCollections(for: itemId)

        var req = URLRequest(url: url)
        req.httpMethod = played ? "POST" : "DELETE"
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (_, res) = try? await session.data(for: req),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            // Roll back on failure
            if let previousSnap { localPlaybackSnapshots[itemId] = previousSnap }
            if wasInPlayed { playedItemIds.insert(itemId) } else { playedItemIds.remove(itemId) }
            if wasExplicitUnplayed { explicitlyUnplayedIds.insert(itemId) } else { explicitlyUnplayedIds.remove(itemId) }
            if !removedResumeItems.isEmpty {
                resumeItems.insert(contentsOf: removedResumeItems, at: 0)
            }
            persistKnownUserDataSets()
            propagateUserDataIntoLoadedCollections(for: itemId)
            return false
        }

        // If an episode was marked watched, silently refresh Next Up so the following episode appears seamlessly
        if played && removedResumeItems.contains(where: \.isEpisode) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let hiddenIds = self.loadHiddenResumeIds()
                let resumeIds = Set(self.resumeItems.map(\.Id))
                let freshNextUp = await self.fetchItems(
                    path: "/Shows/NextUp?UserId=\(self.userId)&Limit=16&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(self.standardItemFields)"
                )
                self.nextUpItems = freshNextUp
                    .filter { !resumeIds.contains($0.Id) && !hiddenIds.contains($0.Id) }
                    .map { self.overlayLiveUserData(on: $0) }
                if let pid = self.activeProfileId {
                    self.persistCurrentHomeSnapshot(for: pid)
                }
            }
        }
        return true
    }

    func setFavorite(itemId: String, favorite: Bool, itemSnapshot: EmbyItem? = nil) async -> Bool {
        guard let url = endpointURL("/Users/\(userId)/FavoriteItems/\(itemId)") else { return false }

        let wasInFav = favoriteItemIds.contains(itemId)
        let wasExplicitUnfav = explicitlyUnfavoritedIds.contains(itemId)
        let previousCachedFavorites = cachedFavoriteItems

        // Optimistic UI update across Home, Library, Search, Favorites & Detail
        verifiedUserDataIds.insert(itemId)
        if favorite {
            explicitlyUnfavoritedIds.remove(itemId)
            favoriteItemIds.insert(itemId)
            if let snap = itemSnapshot, !cachedFavoriteItems.contains(where: { $0.Id == itemId }) {
                cachedFavoriteItems.insert(overlayLiveUserData(on: snap), at: 0)
            }
        } else {
            favoriteItemIds.remove(itemId)
            explicitlyUnfavoritedIds.insert(itemId)
            cachedFavoriteItems.removeAll { $0.Id == itemId }
        }
        persistKnownUserDataSets()
        propagateUserDataIntoLoadedCollections(for: itemId)
        favoritesRevision &+= 1

        var req = URLRequest(url: url)
        req.httpMethod = favorite ? "POST" : "DELETE"
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (_, res) = try? await session.data(for: req),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            // Roll back on failure
            if wasInFav { favoriteItemIds.insert(itemId) } else { favoriteItemIds.remove(itemId) }
            if wasExplicitUnfav { explicitlyUnfavoritedIds.insert(itemId) } else { explicitlyUnfavoritedIds.remove(itemId) }
            cachedFavoriteItems = previousCachedFavorites
            persistKnownUserDataSets()
            propagateUserDataIntoLoadedCollections(for: itemId)
            favoritesRevision &+= 1
            return false
        }
        return true
    }

    func fetchAllFavorites(
        sortBy: String = "DateCreated,SortName",
        sortOrder: String = "Descending",
        watchedFilter: Bool? = nil
    ) async -> [EmbyItem] {
        // Note: Only pass Filters=IsFavorite to the server and apply watchedFilter locally via isEffectivelyPlayed,
        // because custom CDN Emby backends strip Played=false on Filters=IsFavorite responses!
        var comps = URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series,Episode,BoxSet"),
            URLQueryItem(name: "Filters", value: "IsFavorite"),
            URLQueryItem(name: "SortBy", value: sortBy),
            URLQueryItem(name: "SortOrder", value: sortOrder),
            URLQueryItem(name: "Limit", value: "300"),
            URLQueryItem(name: "EnableImageTypes", value: "Primary,Backdrop,Thumb,Logo"),
            URLQueryItem(name: "Fields", value: standardItemFields)
        ]
        let q = comps.percentEncodedQuery ?? ""
        let outcome = await fetchItemsWithStatus(path: "/Users/\(userId)/Items?\(q)")
        if outcome.didSucceed {
            let serverFavIds = Set(outcome.items.map(\.Id)).subtracting(explicitlyUnfavoritedIds)
            if favoriteItemIds != serverFavIds {
                favoriteItemIds = serverFavIds
                persistKnownUserDataSets()
            }
        }
        let overlaid = outcome.items
            .filter { !explicitlyUnfavoritedIds.contains($0.Id) }
            .map { overlayLiveUserData(on: $0) }
        if sortBy == "DateCreated,SortName" && sortOrder == "Descending" {
            self.cachedFavoriteItems = overlaid
        }
        if let watchedFilter {
            return overlaid.filter { isEffectivelyPlayed($0) == watchedFilter }
        }
        return overlaid
    }

    /// Removes an item from "继续观看" immediately and syncs HideFromResume with Emby server
    func removeFromContinueWatching(itemId: String) async {
        localPlaybackSnapshots.removeValue(forKey: itemId)
        markHiddenFromResume(itemId)
        withAnimation(.easeInOut(duration: 0.22)) {
            resumeItems.removeAll { $0.Id == itemId }
            nextUpItems.removeAll { $0.Id == itemId }
        }

        if let hideURL = endpointURL("/Users/\(userId)/Items/\(itemId)/HideFromResume?Hide=true") {
            var req = URLRequest(url: hideURL)
            req.httpMethod = "POST"
            for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
            _ = try? await session.data(for: req)
        }
    }

    // MARK: - Artwork URL Builders (Apple TV / Infuse Multi-Aspect Artwork)

    /// 2:3 Vertical Poster URL
    func posterURL(for item: EmbyItem, maxWidth: Int = 460) -> URL? {
        if item.isEpisode, let seriesId = item.SeriesId {
            if let tag = item.SeriesPrimaryImageTag {
                return endpointURL("/Items/\(seriesId)/Images/Primary?maxWidth=\(maxWidth)&quality=90&tag=\(tag)")
            }
            return endpointURL("/Items/\(seriesId)/Images/Primary?maxWidth=\(maxWidth)&quality=90")
        }
        if let tag = item.ImageTags?["Primary"] {
            return endpointURL("/Items/\(item.Id)/Images/Primary?maxWidth=\(maxWidth)&quality=90&tag=\(tag)")
        }
        return endpointURL("/Items/\(item.Id)/Images/Primary?maxWidth=\(maxWidth)&quality=90")
    }

    /// 16:9 Widescreen Card URL (Used for Up Next, Continue Watching & Episode Thumbnails)
    func wideCardURL(for item: EmbyItem, maxWidth: Int = 760) -> URL? {
        if item.isEpisode {
            if let tag = item.ImageTags?["Primary"] {
                return endpointURL("/Items/\(item.Id)/Images/Primary?maxWidth=\(maxWidth)&quality=88&tag=\(tag)")
            }
            if let thumbTag = item.ImageTags?["Thumb"] {
                return endpointURL("/Items/\(item.Id)/Images/Thumb?maxWidth=\(maxWidth)&quality=88&tag=\(thumbTag)")
            }
        }
        if let thumbTag = item.ImageTags?["Thumb"] {
            return endpointURL("/Items/\(item.Id)/Images/Thumb?maxWidth=\(maxWidth)&quality=88&tag=\(thumbTag)")
        }
        return backdropURL(for: item, maxWidth: maxWidth) ?? posterURL(for: item, maxWidth: maxWidth)
    }

    /// 16:9 Hero & Detail Backdrop URL (returns nil if item has no backdrop, enabling clean ambient poster fallback)
    func backdropURL(for item: EmbyItem, maxWidth: Int = 1920) -> URL? {
        if let tags = item.BackdropImageTags, let first = tags.first {
            return endpointURL("/Items/\(item.Id)/Images/Backdrop/0?maxWidth=\(maxWidth)&quality=90&tag=\(first)")
        }
        if let parentId = item.ParentBackdropItemId,
           let pTags = item.ParentBackdropImageTags, let first = pTags.first {
            return endpointURL("/Items/\(parentId)/Images/Backdrop/0?maxWidth=\(maxWidth)&quality=90&tag=\(first)")
        }
        if item.isEpisode, let seriesId = item.SeriesId {
            return endpointURL("/Items/\(seriesId)/Images/Backdrop/0?maxWidth=\(maxWidth)&quality=90")
        }
        return nil
    }

    /// Transparent Title Logo PNG (Apple TV / Infuse signature Hero & Detail logo)
    func logoURL(for item: EmbyItem, maxWidth: Int = 800) -> URL? {
        if let logoTag = item.ImageTags?["Logo"] {
            return endpointURL("/Items/\(item.Id)/Images/Logo?maxWidth=\(maxWidth)&quality=92&tag=\(logoTag)")
        }
        if let parentLogoId = item.ParentLogoItemId, let parentTag = item.ParentLogoImageTag {
            return endpointURL("/Items/\(parentLogoId)/Images/Logo?maxWidth=\(maxWidth)&quality=92&tag=\(parentTag)")
        }
        return nil
    }

    func personImageURL(for person: EmbyPerson, maxWidth: Int = 260) -> URL? {
        guard let pid = person.Id else { return nil }
        if let tag = person.PrimaryImageTag {
            return endpointURL("/Items/\(pid)/Images/Primary?maxWidth=\(maxWidth)&quality=85&tag=\(tag)")
        }
        return endpointURL("/Items/\(pid)/Images/Primary?maxWidth=\(maxWidth)&quality=85")
    }

    // MARK: - Playback Resolution (Terminus 302 Direct-Play First!)

    func resolvePlaybackStream(
        for item: EmbyItem,
        preferredMediaSourceId: String? = nil,
        useUniversalEngine: Bool = true,
        audioStreamIndex: Int? = nil,
        subtitleStreamIndex: Int? = nil
    ) async -> ResolvedPlaybackStream? {
        // 1. Call PlaybackInfo so both standard Emby & Terminus custom backend return exact DirectStreamUrl & PlaySessionId
        let profile = useUniversalEngine ? Self.universalDirectPlayProfile() : Self.nativeAVPlayerDeviceProfile()

        var queryItems = [
            URLQueryItem(name: "UserId", value: userId),
            URLQueryItem(name: "StartTimeTicks", value: "0"),
            URLQueryItem(name: "IsPlayback", value: "true"),
            URLQueryItem(name: "AutoOpenLiveStream", value: "true"),
            URLQueryItem(name: "MaxStreamingBitrate", value: "200000000")
        ]
        if let msId = preferredMediaSourceId ?? item.MediaSources?.first?.Id {
            queryItems.append(URLQueryItem(name: "MediaSourceId", value: msId))
        }
        if let aIdx = audioStreamIndex {
            queryItems.append(URLQueryItem(name: "AudioStreamIndex", value: "\(aIdx)"))
        }
        if let sIdx = subtitleStreamIndex, sIdx >= 0 {
            queryItems.append(URLQueryItem(name: "SubtitleStreamIndex", value: "\(sIdx)"))
        }

        var comps = URLComponents()
        comps.queryItems = queryItems
        let q = comps.percentEncodedQuery ?? ""

        var pbResponse: EmbyPlaybackInfoResponse?
        if let pbURL = endpointURL("/Items/\(item.Id)/PlaybackInfo?\(q)") {
            var req = URLRequest(url: pbURL)
            req.httpMethod = "POST"
            for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: [String: Any] = ["DeviceProfile": profile]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)

            if let (data, res) = try? await session.data(for: req),
               let http = res as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                pbResponse = try? JSONDecoder().decode(EmbyPlaybackInfoResponse.self, from: data)
            }
        }

        let candidates = pbResponse?.MediaSources ?? item.MediaSources ?? []
        let chosenSource: EmbyMediaSource? = {
            if let wanted = preferredMediaSourceId,
               let match = candidates.first(where: { $0.Id == wanted }) {
                return match
            }
            return candidates.first
        }()

        // Priority 1: DirectStreamUrl returned by PlaybackInfo (Terminus & Emby 302 Direct Play!)
        if let dsPath = chosenSource?.DirectStreamUrl, !dsPath.isEmpty,
           let fullURL = buildAuthenticatedStreamURL(from: dsPath) {
            return ResolvedPlaybackStream(
                url: fullURL,
                headers: redirectSafeStreamHeaders,
                playSessionId: pbResponse?.PlaySessionId,
                mediaSource: chosenSource,
                allMediaSources: candidates,
                modeDescription: "原画直连 Direct Play",
                isHLS: fullURL.path.lowercased().contains(".m3u8"),
                proxyURL: detectProxy(for: fullURL)
            )
        }

        // Priority 2: If Universal Engine OR source supports DirectPlay, build standard static stream URL
        if useUniversalEngine || (chosenSource?.SupportsDirectPlay == true) || chosenSource == nil {
            let msId = chosenSource?.Id ?? preferredMediaSourceId ?? item.Id
            let ext = chosenSource?.Container.map { ".\($0)" } ?? ""
            let rawPath = "/Videos/\(item.Id)/stream\(ext)?static=true&MediaSourceId=\(msId)&DeviceId=\(deviceId)&api_key=\(accessToken)"
            if let fullURL = endpointURL(rawPath) {
                return ResolvedPlaybackStream(
                    url: fullURL,
                    headers: redirectSafeStreamHeaders,
                    playSessionId: pbResponse?.PlaySessionId,
                    mediaSource: chosenSource,
                    allMediaSources: candidates,
                    modeDescription: "原画直连 Direct Play",
                    isHLS: false,
                    proxyURL: detectProxy(for: fullURL)
                )
            }
        }

        // Priority 3: HLS Direct Stream / Remux (for private home Emby servers when using AVPlayer)
        if let transPath = chosenSource?.TranscodingUrl, !transPath.isEmpty,
           let fullURL = buildAuthenticatedStreamURL(from: transPath) {
            return ResolvedPlaybackStream(
                url: fullURL,
                headers: redirectSafeStreamHeaders,
                playSessionId: pbResponse?.PlaySessionId,
                mediaSource: chosenSource,
                allMediaSources: candidates,
                modeDescription: "智能流化 HLS Stream",
                isHLS: true,
                proxyURL: detectProxy(for: fullURL)
            )
        }

        // Fallback static stream
        let fallbackPath = "/Videos/\(item.Id)/stream?static=true&api_key=\(accessToken)"
        guard let fallbackURL = endpointURL(fallbackPath) else { return nil }
        return ResolvedPlaybackStream(
            url: fallbackURL,
            headers: redirectSafeStreamHeaders,
            playSessionId: pbResponse?.PlaySessionId,
            mediaSource: chosenSource,
            allMediaSources: candidates,
            modeDescription: "原画直连 Direct Play",
            isHLS: false,
            proxyURL: detectProxy(for: fallbackURL)
        )
    }

    private func buildAuthenticatedStreamURL(from serverReturnedPath: String) -> URL? {
        if serverReturnedPath.lowercased().hasPrefix("http://") || serverReturnedPath.lowercased().hasPrefix("https://") {
            return URL(string: serverReturnedPath)
        }
        guard var url = endpointURL(serverReturnedPath) else { return nil }
        let abs = url.absoluteString
        if !abs.lowercased().contains("api_key=") && !accessToken.isEmpty {
            let sep = abs.contains("?") ? "&" : "?"
            if let withKey = URL(string: "\(abs)\(sep)api_key=\(accessToken)") {
                url = withKey
            }
        }
        return url
    }

    func externalSubtitleURL(itemId: String, mediaSourceId: String, stream: EmbyMediaStream) -> URL? {
        if let delivery = stream.DeliveryUrl, !delivery.isEmpty {
            return buildAuthenticatedStreamURL(from: delivery)
        }
        let path = "/Videos/\(itemId)/\(mediaSourceId)/Subtitles/\(stream.Index)/0/Stream.vtt?api_key=\(accessToken)"
        return endpointURL(path)
    }

    // MARK: - Emby Server Remote Subtitle Search & Download

    struct RemoteSubtitleResult: Decodable {
        let Id: String
        let Name: String
        let Format: String?
        let ProviderName: String?
        let ThreeLetterISOLanguageName: String?
        let IsHashMatch: Bool?
        let DownloadCount: Int?

        enum CodingKeys: String, CodingKey {
            case Id, Name, Format, ProviderName, ThreeLetterISOLanguageName, IsHashMatch, DownloadCount
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.Id = c.decodeFlexString(.Id) ?? ""
            self.Name = c.decodeFlexString(.Name) ?? ""
            self.Format = c.decodeFlexString(.Format)
            self.ProviderName = c.decodeFlexString(.ProviderName)
            self.ThreeLetterISOLanguageName = c.decodeFlexString(.ThreeLetterISOLanguageName)
            self.IsHashMatch = c.decodeFlexBool(.IsHashMatch)
            self.DownloadCount = c.decodeFlexInt(.DownloadCount)
        }
    }

    func searchServerRemoteSubtitles(itemId: String, language: String, mediaSourceId: String?) async -> [RemoteSubtitleResult] {
        var path = "/Items/\(itemId)/RemoteSearch/Subtitles/\(language)"
        if let msId = mediaSourceId, !msId.isEmpty,
           let encoded = msId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?MediaSourceId=\(encoded)"
        }
        guard let url = endpointURL(path) else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5.0
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, res) = try? await session.data(for: req),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let list = try? JSONDecoder().decode([RemoteSubtitleResult].self, from: data) else {
            return []
        }
        return list.filter { !$0.Id.isEmpty && !$0.Name.isEmpty }
    }

    func downloadServerRemoteSubtitle(itemId: String, subtitleId: String) async -> Bool {
        guard let encodedSubId = subtitleId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = endpointURL("/Items/\(itemId)/RemoteSearch/Subtitles/\(encodedSubId)") else {
            return false
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 14.0
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (_, res) = try? await session.data(for: req),
              let http = res as? HTTPURLResponse else {
            return false
        }
        return (200...299).contains(http.statusCode)
    }

    // MARK: - Automatic Silent macOS System Proxy Passthrough

    func detectProxy(for targetURL: URL) -> String? {
        guard let unmanagedSettings = CFNetworkCopySystemProxySettings() else { return nil }
        let settings = unmanagedSettings.takeRetainedValue()
        let unmanagedProxies = CFNetworkCopyProxiesForURL(targetURL as CFURL, settings)
        let proxies = unmanagedProxies.takeRetainedValue() as? [[String: Any]] ?? []

        for proxy in proxies {
            guard let pType = proxy[kCFProxyTypeKey as String] as? String else { continue }
            if pType == (kCFProxyTypeNone as String) {
                return nil
            }
            if pType == (kCFProxyTypeHTTP as String) || pType == (kCFProxyTypeHTTPS as String),
               let host = proxy[kCFProxyHostNameKey as String] as? String,
               let port = proxy[kCFProxyPortNumberKey as String] as? Int {
                return "http://\(host):\(port)"
            }
        }
        return nil
    }

    // MARK: - Playback Session Progress Sync (Start / Progress / Stopped)

    func reportPlaybackStart(itemId: String, mediaSourceId: String?, playSessionId: String?, positionTicks: Int64) async {
        unmarkHiddenFromResume(itemId)
        var payload: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": max(positionTicks, 0),
            "IsPaused": false,
            "CanSeek": true,
            "PlayMethod": "DirectPlay"
        ]
        if let ms = mediaSourceId { payload["MediaSourceId"] = ms }
        if let ps = playSessionId { payload["PlaySessionId"] = ps }
        await postSessionEvent(path: "/Sessions/Playing", payload: payload)
    }

    func reportPlaybackProgress(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        isPaused: Bool
    ) async {
        var payload: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": max(positionTicks, 0),
            "IsPaused": isPaused,
            "CanSeek": true,
            "PlayMethod": "DirectPlay"
        ]
        if let ms = mediaSourceId { payload["MediaSourceId"] = ms }
        if let ps = playSessionId { payload["PlaySessionId"] = ps }
        await postSessionEvent(path: "/Sessions/Playing/Progress", payload: payload)
    }

    func reportPlaybackStopped(itemId: String, mediaSourceId: String?, playSessionId: String?, positionTicks: Int64) async {
        var payload: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": max(positionTicks, 0)
        ]
        if let ms = mediaSourceId { payload["MediaSourceId"] = ms }
        if let ps = playSessionId { payload["PlaySessionId"] = ps }
        await postSessionEvent(path: "/Sessions/Playing/Stopped", payload: payload)
    }

    private func postSessionEvent(path: String, payload: [String: Any]) async {
        guard let url = endpointURL(path) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        _ = try? await session.data(for: req)
    }

    // MARK: - Internal Item Fetch Helpers

    private func fetchItems(path: String) async -> [EmbyItem] {
        await fetchItemsWithCount(path: path).items
    }

    private func fetchItemsWithCount(path: String) async -> (items: [EmbyItem], total: Int) {
        let res = await fetchItemsWithStatus(path: path)
        return (res.items, res.total)
    }

    private func fetchItemsWithStatus(path: String) async -> (items: [EmbyItem], total: Int, didSucceed: Bool) {
        guard let url = endpointURL(path) else { return ([], 0, false) }
        var req = URLRequest(url: url)
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }

        do {
            let (data, res) = try await session.data(for: req)
            if let http = res as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                if http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 429 {
                    self.errorMessage = describeHTTPError(statusCode: http.statusCode)
                }
                return ([], 0, false)
            }
            if let wrapped = try? JSONDecoder().decode(EmbyItemsResponse.self, from: data) {
                harvestPositiveUserData(from: wrapped.Items)
                let overlaid = wrapped.Items.map { overlayLiveUserData(on: $0) }
                return (overlaid, wrapped.TotalRecordCount ?? overlaid.count, true)
            }
            if let array = try? JSONDecoder().decode([EmbyItem].self, from: data) {
                harvestPositiveUserData(from: array)
                let overlaid = array.map { overlayLiveUserData(on: $0) }
                return (overlaid, overlaid.count, true)
            }
        } catch {
            // Silently return empty on transient cancellations
        }
        return ([], 0, false)
    }

    // MARK: - Device Profiles

    private static func universalDirectPlayProfile() -> [String: Any] {
        [
            "Name": "Lutra Mac Universal DirectPlay",
            "MaxStreamingBitrate": 200_000_000,
            "MaxStaticBitrate": 200_000_000,
            "DirectPlayProfiles": [
                [
                    "Container": "mkv,mp4,m4v,mov,webm,avi,ts,m2ts,flv,wmv,mpg,mpeg,ogv,strm",
                    "Type": "Video"
                ],
                [
                    "Container": "mp3,aac,m4a,flac,alac,wav,ogg,opus,wma",
                    "Type": "Audio"
                ]
            ],
            "TranscodingProfiles": [],
            "SubtitleProfiles": [
                ["Format": "srt", "Method": "Embed"],
                ["Format": "srt", "Method": "External"],
                ["Format": "subrip", "Method": "Embed"],
                ["Format": "subrip", "Method": "External"],
                ["Format": "ass", "Method": "Embed"],
                ["Format": "ass", "Method": "External"],
                ["Format": "ssa", "Method": "Embed"],
                ["Format": "ssa", "Method": "External"],
                ["Format": "pgssub", "Method": "Embed"],
                ["Format": "dvdsub", "Method": "Embed"],
                ["Format": "vtt", "Method": "External"]
            ]
        ]
    }

    private static func nativeAVPlayerDeviceProfile() -> [String: Any] {
        [
            "Name": "Lutra Mac AVPlayer",
            "MaxStreamingBitrate": 140_000_000,
            "MaxStaticBitrate": 140_000_000,
            "DirectPlayProfiles": [
                [
                    "Container": "mp4,m4v,mov",
                    "Type": "Video",
                    "VideoCodec": "h264,hevc,h265,av1,mpeg4",
                    "AudioCodec": "aac,ac3,eac3,mp3,flac,alac,pcm"
                ]
            ],
            "TranscodingProfiles": [
                [
                    "Container": "mp4",
                    "Type": "Video",
                    "VideoCodec": "h264,hevc",
                    "AudioCodec": "aac,ac3,eac3,mp3,alac",
                    "Protocol": "hls",
                    "Context": "Streaming",
                    "MaxAudioChannels": "8",
                    "MinSegments": 1,
                    "BreakOnNonKeyFrames": true
                ]
            ],
            "SubtitleProfiles": [
                ["Format": "vtt", "Method": "External"],
                ["Format": "srt", "Method": "External"],
                ["Format": "subrip", "Method": "External"],
                ["Format": "ass", "Method": "External"],
                ["Format": "ssa", "Method": "External"],
                ["Format": "mov_text", "Method": "Embed"],
                ["Format": "pgssub", "Method": "Encode"]
            ]
        ]
    }
}
