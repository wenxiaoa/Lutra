import Foundation
import SwiftUI

// MARK: - Resolved Stream Descriptor

struct ResolvedPlaybackStream {
    let url: URL
    let headers: [String: String]
    let playSessionId: String?
    let mediaSource: EmbyMediaSource?
    let allMediaSources: [EmbyMediaSource]
    let playMethod: EmbyPlayMethod
    let modeDescription: String
    let isHLS: Bool
    let proxyURL: String?
}

enum PlayerEnginePreference: String, CaseIterable, Identifiable {
    case universalMetal = "mpv"
    case nativeAVKit = "avkit"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .universalMetal: return "原生 Metal + libplacebo 硬解引擎（杜比视界 P5/P8 色彩重塑 / MKV / ASS 特效）"
        case .nativeAVKit: return "Apple 原生 AVPlayer（适合 MP4 / 支持系统画中画与隔空播放）"
        }
    }
}

// MARK: - Emby / Terminus Core Service

@MainActor
final class EmbyService: ObservableObject {
    // Active connection state
    @Published var serverURL: String = ""
    @Published var apiPrefix: String = "/emby"
    @Published var serverName: String = "Emby"
    @Published var username: String = ""
    @Published var accessToken: String = ""
    @Published var userId: String = ""

    // Monotonic session epoch incremented on every profile switch, re-auth, or logout (`A -> B -> A` safe!)
    @Published private(set) var sessionEpoch: UInt64 = 0

    // Saved server profiles (with Terminus backup lines; accessTokens live ONLY in Keychain!)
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

    // Local playback progress cache + library/favorites customization revision counters
    struct LocalPlaybackSnapshot: Equatable {
        let seconds: Double
        let duration: Double
        var updatedAt: Date
        var serverConfirmed: Bool
    }

    @Published var localPlaybackSnapshots: [String: LocalPlaybackSnapshot] = [:]
    @Published var libraryPrefsRevision: Int = 0
    @Published var favoritesRevision: Int = 0
    @Published var cachedFavoriteItems: [EmbyItem] = []

    // Authoritative cross-view UserData overlay sets & franchise caches (managed in EmbyService+*.swift extensions)
    @Published var favoriteItemIds: Set<String> = []
    @Published var playedItemIds: Set<String> = []
    var explicitlyUnfavoritedIds: Set<String> = []
    var explicitlyUnplayedIds: Set<String> = []
    var verifiedUserDataIds: Set<String> = []
    var inFlightUserDataProbeIds: Set<String> = []
    var itemUserDataMutationSeq: [String: UInt64] = [:]
    var pendingViewportProbeIds: [String] = []
    var viewportProbeWorkerTask: Task<Void, Never>? = nil
    var movieDetailMemoryCache: [String: EmbyItem] = [:]
    var franchiseCollectionCache: [String: (title: String, items: [EmbyItem])] = [:]

    // Serial snapshot writer to prevent older disk writes from overwriting newer state or resurrecting deleted profiles
    let snapshotWriteQueue = DispatchQueue(label: "com.local.lutra.homeSnapshotWriter", qos: .utility)

    // Graceful Cmd+Q termination hook for active playback session
    struct ActivePlaybackSessionHook {
        let stamp: SessionStamp?
        let item: EmbyItem
        let mediaSourceId: String?
        let playSessionId: String?
        let playMethod: EmbyPlayMethod
        let hasReportedStart: () -> Bool
        let currentPositionProvider: () -> (seconds: Double, duration: Double)
        let consumeStopIntent: () -> PlayerSessionLifecycle.StopPayload?
        let engineShutdown: () -> Void
    }
    var activeSessionHook: ActivePlaybackSessionHook?

    // Preferences
    @Published var enginePreference: PlayerEnginePreference {
        didSet { defaults.set(enginePreference.rawValue, forKey: "emby_engine_pref") }
    }

    let deviceId: String
    let defaults: UserDefaults
    let session: URLSession
    let homeSnapshotDirectory: URL?
    let standardItemFields = "Overview,OriginalTitle,ProviderIds,Chapters,PrimaryImageAspectRatio,MediaSources,MediaStreams,Genres,DateCreated,PremiereDate,Taglines"

    var isLoggedIn: Bool {
        !accessToken.isEmpty && !userId.isEmpty && !serverURL.isEmpty && activeProfileId != nil
    }

    var currentSessionStamp: SessionStamp? {
        guard isLoggedIn, let pid = activeProfileId else { return nil }
        return SessionStamp(profileId: pid, epoch: sessionEpoch)
    }

    func isCurrentSession(_ stamp: SessionStamp?) -> Bool {
        guard let stamp, let current = currentSessionStamp else { return false }
        return stamp == current
    }

    var activeProfile: SavedServerProfile? {
        guard let id = activeProfileId else { return nil }
        return savedServers.first(where: { $0.id == id })
    }

    var activeServerOriginURL: URL? {
        URL(string: cleanBaseURL)
    }

    init(
        defaults: UserDefaults = .standard,
        customSession: URLSession? = nil,
        autoLoadProfiles: Bool = true,
        homeSnapshotDirectory: URL? = nil
    ) {
        self.defaults = defaults
        self.homeSnapshotDirectory = homeSnapshotDirectory
        if autoLoadProfiles && defaults === UserDefaults.standard {
            Self.migrateLegacyDefaultsIfNeeded()
        }

        if let savedDevice = defaults.string(forKey: "emby_device_id"), !savedDevice.isEmpty {
            self.deviceId = savedDevice
        } else {
            let newId = UUID().uuidString.lowercased()
            defaults.set(newId, forKey: "emby_device_id")
            self.deviceId = newId
        }

        self.enginePreference = PlayerEnginePreference(rawValue: defaults.string(forKey: "emby_engine_pref") ?? "") ?? .universalMetal

        if let customSession {
            self.session = customSession
        } else {
            self.session = NetworkSessionFactory.makeDefaultSession(
                timeout: 25,
                maxConnectionsPerHost: 4,
                userAgent: ClientIdentity.userAgent
            )
        }

        if autoLoadProfiles {
            loadSavedProfiles()
        }
    }

    // MARK: - Profile Persistence & Backup Line Management (Keychain-Only Credentials)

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
        var didScrubLegacyPlaintext = false
        var lastKeychainWarning: String? = nil

        if let data = defaults.data(forKey: "emby_saved_profiles_v1"),
           var decoded = try? JSONDecoder().decode([SavedServerProfile].self, from: data) {
            for idx in decoded.indices {
                let pid = decoded[idx].id
                let legacyPlaintext = decoded[idx].accessToken
                if !legacyPlaintext.isEmpty {
                    didScrubLegacyPlaintext = true
                }
                switch KeychainStore.readTokenResult(for: pid) {
                case .found(let kcToken):
                    decoded[idx].accessToken = kcToken
                case .notFound:
                    if !legacyPlaintext.isEmpty {
                        let saveRes = KeychainStore.saveTokenResult(legacyPlaintext, for: pid)
                        if !saveRes.isSuccess {
                            lastKeychainWarning = saveRes.errorDescription
                            decoded[idx].accessToken = ""
                        }
                    } else {
                        decoded[idx].accessToken = ""
                    }
                case .failure(let status):
                    lastKeychainWarning = KeychainStore.describeStatus(status)
                    decoded[idx].accessToken = ""
                }
            }
            self.savedServers = decoded
        }

        if didScrubLegacyPlaintext {
            _ = persistProfiles(saveTokensToKeychain: false)
        }

        let lastActiveId = defaults.string(forKey: "emby_active_profile_id")
        if let id = lastActiveId, let prof = savedServers.first(where: { $0.id == id }) {
            if !prof.accessToken.isEmpty {
                applyProfile(prof)
            } else {
                self.errorMessage = lastKeychainWarning ?? "无法从系统钥匙串读取已保存的登录凭据，请重新登录"
            }
        } else if let first = savedServers.first, lastActiveId != nil, !first.accessToken.isEmpty {
            applyProfile(first)
        }
    }

    @discardableResult
    private func persistProfiles(saveTokensToKeychain: Bool = true) -> Bool {
        var allKeychainOK = true
        var scrubbedForDefaults: [SavedServerProfile] = []
        scrubbedForDefaults.reserveCapacity(savedServers.count)

        for prof in savedServers {
            if saveTokensToKeychain && !prof.accessToken.isEmpty {
                let res = KeychainStore.saveTokenResult(prof.accessToken, for: prof.id)
                if !res.isSuccess {
                    allKeychainOK = false
                    self.errorMessage = "无法将登录凭据安全写入系统钥匙串：\(res.errorDescription ?? "")"
                }
            }
            // NEVER write plaintext accessToken to UserDefaults!
            var copy = prof
            copy.accessToken = ""
            scrubbedForDefaults.append(copy)
        }

        if let data = try? JSONEncoder().encode(scrubbedForDefaults) {
            defaults.set(data, forKey: "emby_saved_profiles_v1")
        }
        if let activeProfileId {
            defaults.set(activeProfileId, forKey: "emby_active_profile_id")
        } else {
            defaults.removeObject(forKey: "emby_active_profile_id")
        }
        return allKeychainOK
    }

    func applyProfile(_ profile: SavedServerProfile) {
        let resolvedToken: String = {
            if !profile.accessToken.isEmpty { return profile.accessToken }
            if case .found(let tok) = KeychainStore.readTokenResult(for: profile.id) {
                return tok
            }
            return ""
        }()

        resetVolatileSessionState()
        self.sessionEpoch &+= 1
        self.activeProfileId = profile.id
        self.serverURL = profile.activeURL
        self.apiPrefix = profile.apiPrefix
        self.serverName = profile.name
        self.userId = profile.userId
        self.username = profile.username
        self.accessToken = resolvedToken
        if resolvedToken.isEmpty {
            self.errorMessage = "该账号的登录凭据不可用或已失效，请重新登录"
        }

        if let idx = savedServers.firstIndex(where: { $0.id == profile.id }),
           savedServers[idx].accessToken != resolvedToken {
            savedServers[idx].accessToken = resolvedToken
        }

        SeriesPlaybackMemoryStore.shared.switchProfile(to: profile.id)
        ImagePipeline.shared.resetMemoryForAccountSwitch()
        loadKnownUserDataSets(for: profile.id)
        _ = persistProfiles()
        loadCachedHomeSnapshot(for: profile.id)
    }

    private func resetVolatileSessionState() {
        viewportProbeWorkerTask?.cancel()
        viewportProbeWorkerTask = nil
        pendingViewportProbeIds.removeAll()
        activeSessionHook = nil
        isLoadingHome = false
        errorMessage = nil

        libraries = []
        resumeItems = []
        nextUpItems = []
        latestMovies = []
        latestShows = []
        librarySections = []
        cachedFavoriteItems = []

        localPlaybackSnapshots.removeAll()
        favoriteItemIds.removeAll()
        playedItemIds.removeAll()
        explicitlyUnfavoritedIds.removeAll()
        explicitlyUnplayedIds.removeAll()
        verifiedUserDataIds.removeAll()
        inFlightUserDataProbeIds.removeAll()
        itemUserDataMutationSeq.removeAll()
        movieDetailMemoryCache.removeAll()
        franchiseCollectionCache.removeAll()
        Self.clearWikidataSeriesMemo()
    }

    // MARK: - Local SWR Home Snapshot Cache (< 15ms Cold Launch)

    static func homeSnapshotFileURL(for profileId: String, directoryOverride: URL? = nil) -> URL? {
        let cacheDir: URL
        if let directoryOverride {
            cacheDir = directoryOverride
        } else {
            guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                return nil
            }
            cacheDir = appSupport.appendingPathComponent("Lutra/HomeCache", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let safeFileName = Data(profileId.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return cacheDir.appendingPathComponent("home_\(safeFileName).json")
    }

    func homeSnapshotFileURL(for profileId: String) -> URL? {
        Self.homeSnapshotFileURL(for: profileId, directoryOverride: homeSnapshotDirectory)
    }

    private func loadCachedHomeSnapshot(for profileId: String) {
        guard let url = homeSnapshotFileURL(for: profileId),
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

    func persistCurrentHomeSnapshot(for profileId: String) {
        guard savedServers.contains(where: { $0.id == profileId }),
              let url = homeSnapshotFileURL(for: profileId) else { return }
        let snapshot = HomeSnapshotCache(
            libraries: libraries,
            resumeItems: resumeItems,
            nextUpItems: nextUpItems,
            latestMovies: latestMovies,
            latestShows: latestShows,
            sections: librarySections.map { CachedLibraryShelf(library: $0.library, items: $0.items) },
            savedAt: Date()
        )
        guard let encoded = try? JSONEncoder().encode(snapshot) else { return }
        snapshotWriteQueue.async {
            try? encoded.write(to: url, options: .atomic)
        }
    }

    private func deleteCachedHomeSnapshot(for profileId: String) {
        guard let url = homeSnapshotFileURL(for: profileId) else { return }
        snapshotWriteQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Graceful App Termination Flush (Cmd + Q Safe Progress Sync)

    func flushActivePlaybackBeforeTermination() async {
        guard let hook = activeSessionHook else { return }
        activeSessionHook = nil

        let stopPayload = hook.consumeStopIntent()
        let (finalPos, knownDur) = hook.currentPositionProvider()
        if finalPos > 2 && isCurrentSession(hook.stamp) {
            recordLocalPlaybackProgress(item: hook.item, seconds: finalPos, knownDuration: knownDur, serverConfirmed: false)
            if let pid = activeProfileId, let url = homeSnapshotFileURL(for: pid) {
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
                    snapshotWriteQueue.sync {
                        try? encoded.write(to: url, options: .atomic)
                    }
                }
            }
        }

        let didStart = (stopPayload?.shouldReportStop ?? hook.hasReportedStart())
        hook.engineShutdown()

        guard didStart, stopPayload != nil else { return }
        let stopTicks = Int64(min(max(finalPos, 0), 864_000) * 10_000_000)
        let capturedStamp = hook.stamp

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor [weak self] in
                await self?.reportPlaybackStopped(
                    itemId: hook.item.Id,
                    mediaSourceId: hook.mediaSourceId,
                    playSessionId: hook.playSessionId,
                    positionTicks: stopTicks,
                    stamp: capturedStamp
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
            _ = persistProfiles(saveTokensToKeychain: false)
        }
        await fetchHomeContent(force: true)
    }

    func addBackupLine(_ rawLine: String) {
        let normalized = Self.normalizeServerURL(rawLine)
        guard !normalized.isEmpty,
              let idx = savedServers.firstIndex(where: { $0.id == activeProfileId }) else { return }
        if !savedServers[idx].allLines.contains(normalized) {
            savedServers[idx].backupURLs.append(normalized)
            _ = persistProfiles(saveTokensToKeychain: false)
        }
    }

    func removeBackupLine(_ line: String) {
        guard let idx = savedServers.firstIndex(where: { $0.id == activeProfileId }) else { return }
        savedServers[idx].backupURLs.removeAll { $0 == line }
        if savedServers[idx].activeURL == line {
            savedServers[idx].activeURL = savedServers[idx].primaryURL
            self.serverURL = savedServers[idx].primaryURL
        }
        _ = persistProfiles(saveTokensToKeychain: false)
    }

    func updateServerDisplayName(_ rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = savedServers.firstIndex(where: { $0.id == activeProfileId }) else { return }
        savedServers[idx].name = trimmed
        self.serverName = trimmed
        _ = persistProfiles(saveTokensToKeychain: false)
    }

    private var hiddenResumeStorageKey: String {
        "emby_hidden_resume_\(activeProfileId ?? "default")"
    }

    func loadHiddenResumeIds() -> Set<String> {
        let arr = defaults.stringArray(forKey: hiddenResumeStorageKey) ?? []
        return Set(arr)
    }

    func markHiddenFromResume(_ itemId: String) {
        var current = loadHiddenResumeIds()
        current.insert(itemId)
        defaults.set(Array(current), forKey: hiddenResumeStorageKey)
    }

    func unmarkHiddenFromResume(_ itemId: String) {
        var current = loadHiddenResumeIds()
        if current.remove(itemId) != nil {
            defaults.set(Array(current), forKey: hiddenResumeStorageKey)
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
        Set(defaults.stringArray(forKey: hiddenLibrariesKey) ?? [])
    }

    func loadOrderedLibraryIds() -> [String] {
        defaults.stringArray(forKey: orderedLibrariesKey) ?? []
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
        defaults.set(Array(hidden), forKey: hiddenLibrariesKey)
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
        defaults.set(ids, forKey: orderedLibrariesKey)
        libraryPrefsRevision &+= 1
        reorderLoadedSections(using: ids)
    }

    func moveLibraryToTop(libId: String) {
        var ids = orderedAllLibraries.map(\.Id)
        guard let idx = ids.firstIndex(of: libId), idx > 0 else { return }
        ids.remove(at: idx)
        ids.insert(libId, at: 0)
        defaults.set(ids, forKey: orderedLibrariesKey)
        libraryPrefsRevision &+= 1
        Task { await fetchHomeContent(force: true) }
    }

    func resetLibraryDisplayPreferences() {
        defaults.removeObject(forKey: hiddenLibrariesKey)
        defaults.removeObject(forKey: orderedLibrariesKey)
        libraryPrefsRevision &+= 1
        Task { await fetchHomeContent(force: true) }
    }

    private func reorderLoadedSections(using orderedIds: [String]) {
        var rank: [String: Int] = [:]
        for (i, id) in orderedIds.enumerated() { rank[id] = i }
        librarySections.sort { (rank[$0.library.Id] ?? 999) < (rank[$1.library.Id] ?? 999) }
    }

    func deleteServerProfile(_ profile: SavedServerProfile) {
        KeychainStore.deleteToken(for: profile.id)
        deleteCachedHomeSnapshot(for: profile.id)
        deleteKnownUserDataSets(for: profile.id)
        defaults.removeObject(forKey: "emby_hidden_resume_\(profile.id)")
        defaults.removeObject(forKey: "emby_hidden_libs_\(profile.id)")
        defaults.removeObject(forKey: "emby_ordered_libs_\(profile.id)")
        SeriesPlaybackMemoryStore.shared.deleteData(for: profile.id)
        OnlineSubtitleService.shared.deleteData(forProfile: profile.id)
        SearchHistoryStore.clear(for: profile.id, defaults: defaults)

        savedServers.removeAll { $0.id == profile.id }
        if activeProfileId == profile.id {
            if let next = savedServers.first, !next.accessToken.isEmpty {
                applyProfile(next)
                Task { await fetchHomeContent(force: true) }
            } else {
                logout()
                _ = persistProfiles(saveTokensToKeychain: false)
            }
        } else {
            _ = persistProfiles(saveTokensToKeychain: false)
        }
    }

    func logout() {
        resetVolatileSessionState()
        sessionEpoch &+= 1
        accessToken = ""
        userId = ""
        serverURL = ""
        username = ""
        activeProfileId = nil
        SeriesPlaybackMemoryStore.shared.switchProfile(to: nil)
        ImagePipeline.shared.resetMemoryForAccountSwitch()
        defaults.removeObject(forKey: "emby_active_profile_id")
    }

    // MARK: - URL & Headers Construction

    static func normalizeServerURL(_ raw: String) -> String {
        var str = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !str.isEmpty else { return "" }
        if !str.lowercased().hasPrefix("http://") && !str.lowercased().hasPrefix("https://") {
            let hostPart = str.split(separator: "/").first?.split(separator: ":").first.map(String.init) ?? str
            let isLocal = NetworkSessionFactory.isLocalNetworkHost(hostPart)
            str = (isLocal ? "http://" : "https://") + str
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
        ClientIdentity.embyAuthorizationHeader(deviceId: deviceId, token: accessToken)
    }

    var standardHeaders: [String: String] {
        var h: [String: String] = [
            "X-Emby-Authorization": clientAuthHeaderValue,
            "Accept": "application/json",
            "User-Agent": ClientIdentity.userAgent
        ]
        if !accessToken.isEmpty {
            h["X-Emby-Token"] = accessToken
        }
        return h
    }

    var redirectSafeStreamHeaders: [String: String] {
        [
            "User-Agent": ClientIdentity.userAgent
        ]
    }

    nonisolated static func redactSensitiveTokens(in raw: String) -> String {
        NetworkSessionFactory.redactSensitiveTokens(in: raw)
    }

    func endpointURL(_ path: String, baseOverride: String? = nil, prefixOverride: String? = nil) -> URL? {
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
        NetworkSessionFactory.classifyHTTPStatus(statusCode).userMessage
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
        guard !normalizedBase.isEmpty, let parsedServerURL = URL(string: normalizedBase), parsedServerURL.host?.isEmpty == false else {
            errorMessage = "请输入有效的 Emby 服务器地址"
            return false
        }

        let cleanUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty else {
            errorMessage = "请输入用户名"
            return false
        }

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
            request.setValue(ClientIdentity.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(
                ClientIdentity.embyAuthorizationHeader(deviceId: deviceId, token: nil),
                forHTTPHeaderField: "X-Emby-Authorization"
            )

            let payload: [String: String] = [
                "Username": cleanUser,
                "Pw": password
            ]
            request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

            let loginStartedAt = CFAbsoluteTimeGetCurrent()
            do {
                let (data, response) = try await session.data(for: request)
                let loginDurMs = Int((CFAbsoluteTimeGetCurrent() - loginStartedAt) * 1000)
                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 404 && prefix == "/emby" {
                        DiagnosticsLogger.shared.record(category: "network", route: "/Users/AuthenticateByName", statusCode: 404, durationMs: loginDurMs, outcome: "prefix-miss")
                        continue
                    }
                    if !(200...299).contains(http.statusCode) {
                        DiagnosticsLogger.shared.record(category: "network", route: "/Users/AuthenticateByName", statusCode: http.statusCode, durationMs: loginDurMs, outcome: "HTTP-\(http.statusCode)", isError: true)
                        lastError = describeHTTPError(statusCode: http.statusCode)
                        break
                    }
                }
                let loginStatus = (response as? HTTPURLResponse)?.statusCode

                let auth = try JSONDecoder().decode(EmbyAuthResponse.self, from: data)
                guard !auth.AccessToken.isEmpty, !auth.User.Id.isEmpty else {
                    DiagnosticsLogger.shared.record(category: "network", route: "/Users/AuthenticateByName", statusCode: loginStatus, durationMs: loginDurMs, outcome: "auth-invalid", isError: true)
                    lastError = "服务端返回的登录凭据无效，请稍后重试"
                    break
                }

                let profileId = "\(normalizedBase)|\(auth.User.Id)"
                let keychainResult = KeychainStore.saveTokenResult(auth.AccessToken, for: profileId)
                guard keychainResult.isSuccess else {
                    DiagnosticsLogger.shared.record(category: "network", route: "/Users/AuthenticateByName", statusCode: loginStatus, durationMs: loginDurMs, outcome: "keychain-error", isError: true)
                    lastError = "无法将登录凭据安全写入系统钥匙串：\(keychainResult.errorDescription ?? "")"
                    break
                }

                DiagnosticsLogger.shared.record(category: "network", route: "/Users/AuthenticateByName", statusCode: loginStatus, durationMs: loginDurMs, outcome: "ok")

                var resolvedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                if resolvedName.isEmpty {
                    if let info = await fetchPublicInfo(base: normalizedBase, prefix: prefix),
                       let sName = info.ServerName, !sName.isEmpty {
                        resolvedName = sName
                    } else {
                        resolvedName = parsedServerURL.host ?? "Emby 媒体库"
                    }
                }

                let normalizedBackups = backupLines
                    .map { Self.normalizeServerURL($0) }
                    .filter { !$0.isEmpty && $0 != normalizedBase }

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
                let loginDurMs = Int((CFAbsoluteTimeGetCurrent() - loginStartedAt) * 1000)
                let failure = NetworkSessionFactory.classifyError(error, serverURL: parsedServerURL)
                if failure.isCancellation { return false }
                DiagnosticsLogger.shared.record(category: "network", route: "/Users/AuthenticateByName", durationMs: loginDurMs, outcome: failure.diagnosticCode ?? "network-error", isError: true)
                lastError = failure.userMessage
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
        req.setValue(ClientIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, res) = try? await session.data(for: req),
              let http = res as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        return try? JSONDecoder().decode(EmbyPublicSystemInfo.self, from: data)
    }

    // MARK: - Home Content (Watch Now + Libraries, Direct On-Demand Mode)

    func fetchHomeContent(force: Bool = false) async {
        guard let stamp = currentSessionStamp else { return }
        if isLoadingHome && !force { return }
        isLoadingHome = true
        errorMessage = nil
        defer {
            if isCurrentSession(stamp) {
                isLoadingHome = false
            }
        }

        async let viewsTask = fetchViewsResult(stamp: stamp)
        async let favoritesTask: Void = syncFavoritesRegistryFromServer(stamp: stamp)
        async let resumeTask = fetchItemsWithResult(
            path: "/Users/\(userId)/Items/Resume?Limit=16&Recursive=true&MediaTypes=Video&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)",
            stamp: stamp
        )
        async let nextUpTask = fetchNextUpResult(stamp: stamp)

        let viewsOutcome = await viewsTask
        _ = await favoritesTask
        let resumeOutcome = await resumeTask
        let nextUpOutcome = await nextUpTask

        guard isCurrentSession(stamp) else { return }

        let hiddenIds = loadHiddenResumeIds()
        let filteredResume = resumeOutcome.items
            .filter { !hiddenIds.contains($0.Id) }
            .map { overlayFreshLocalProgress(on: $0) }
        let resumeIds = Set(filteredResume.map(\.Id))
        let filteredNextUp = nextUpOutcome.items
            .filter { !resumeIds.contains($0.Id) && !hiddenIds.contains($0.Id) }
            .map { overlayFreshLocalProgress(on: $0) }

        let orderedViews = sortLibrariesByUserOrder(viewsOutcome.items)
        let hiddenLibs = loadHiddenLibraryIds()
        let enabledViews = orderedViews.filter { !hiddenLibs.contains($0.Id) }

        let curatedViews: [EmbyItem] = {
            let nonAggregate = enabledViews.filter { !$0.Name.hasPrefix("全部") }
            return nonAggregate.isEmpty ? enabledViews : nonAggregate
        }()

        let targetLibs = Array(curatedViews.prefix(12))
        let capturedUserId = userId
        let capturedFields = standardItemFields
        var indexedSections: [(Int, EmbyItem, [EmbyItem])] = []
        await withTaskGroup(of: (Int, EmbyItem, [EmbyItem]).self) { group in
            for (index, lib) in targetLibs.enumerated() {
                group.addTask { [weak self] in
                    guard let self else { return (index, lib, []) }
                    let latestInLib = await self.fetchItems(
                        path: "/Users/\(capturedUserId)/Items/Latest?ParentId=\(lib.Id)&Limit=16&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(capturedFields)",
                        stamp: stamp
                    )
                    return (index, lib, latestInLib)
                }
            }
            for await entry in group where !entry.2.isEmpty {
                indexedSections.append(entry)
            }
        }
        guard isCurrentSession(stamp) else { return }

        let sections = indexedSections
            .sorted { $0.0 < $1.0 }
            .map { (library: $0.1, items: $0.2.map { self.overlayLiveUserData(on: $0) }) }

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
                path: "/Users/\(userId)/Items/Latest?Limit=20&IncludeItemTypes=Movie&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)",
                stamp: stamp
            )
            async let showsTask = fetchItems(
                path: "/Users/\(userId)/Items/Latest?Limit=20&IncludeItemTypes=Series&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)",
                stamp: stamp
            )
            resolvedMovies = await moviesTask.filter { !$0.isEpisode }
            resolvedShows = await showsTask.filter { !$0.isEpisode }
        }

        guard isCurrentSession(stamp) else { return }

        // Surface auth/permission/rate-limit errors immediately; otherwise treat optional
        // NextUp failures (e.g. HTTP 400 on custom Emby forks) as non-fatal when core shelves load.
        let authOrLimitFailure = [viewsOutcome.failure, resumeOutcome.failure, nextUpOutcome.failure]
            .compactMap { $0 }
            .first { f in
                switch f.kind {
                case .unauthorized, .forbidden, .rateLimited: return true
                default: return false
                }
            }
        let hasCoreHomeContent = !sections.isEmpty || !resolvedMovies.isEmpty || !resolvedShows.isEmpty
        if let authOrLimitFailure {
            self.errorMessage = authOrLimitFailure.userMessage
        } else if !viewsOutcome.didSucceed && !hasCoreHomeContent {
            if let coreFailure = [viewsOutcome.failure, resumeOutcome.failure].compactMap({ $0 }).first(where: { !$0.isCancellation }) {
                self.errorMessage = coreFailure.userMessage
            }
        } else if let viewsFailure = viewsOutcome.failure, !viewsFailure.isCancellation,
                  viewsOutcome.items.isEmpty && !resumeOutcome.didSucceed {
            self.errorMessage = viewsFailure.userMessage
        }

        withAnimation(.easeOut(duration: 0.32)) {
            if viewsOutcome.didSucceed || !orderedViews.isEmpty {
                self.libraries = orderedViews
            }
            if resumeOutcome.didSucceed || !filteredResume.isEmpty {
                self.resumeItems = filteredResume.map { overlayLiveUserData(on: $0) }
            }
            if nextUpOutcome.didSucceed || !filteredNextUp.isEmpty {
                self.nextUpItems = filteredNextUp.map { overlayLiveUserData(on: $0) }
            }
            if !sections.isEmpty {
                self.librarySections = sections
            }
            if !resolvedMovies.isEmpty {
                self.latestMovies = resolvedMovies.map { overlayLiveUserData(on: $0) }
            }
            if !resolvedShows.isEmpty {
                self.latestShows = resolvedShows.map { overlayLiveUserData(on: $0) }
            }
        }

        let anyHomeRequestSucceeded = viewsOutcome.didSucceed || resumeOutcome.didSucceed || nextUpOutcome.didSucceed || hasCoreHomeContent
        if anyHomeRequestSucceeded {
            persistCurrentHomeSnapshot(for: stamp.profileId)
        }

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
            let candidates = Array(homeFavoriteCandidates)
            Task { @MainActor [weak self] in
                guard let self else { return }
                for id in candidates {
                    guard !Task.isCancelled, self.isCurrentSession(stamp) else { break }
                    await self.probeItemUserDataIfNeeded(itemId: id, stamp: stamp)
                }
            }
        }
    }

    func fetchViews() async -> [EmbyItem] {
        await fetchViewsResult(stamp: currentSessionStamp).items
    }

    private func fetchViewsResult(stamp: SessionStamp?) async -> (items: [EmbyItem], total: Int, didSucceed: Bool, failure: NetworkFailure?) {
        await fetchItemsWithResult(path: "/Users/\(userId)/Views", stamp: stamp)
    }

    func fetchNextUpResult(stamp: SessionStamp?) async -> (items: [EmbyItem], total: Int, didSucceed: Bool, failure: NetworkFailure?) {
        let primaryPath = "/Shows/NextUp?UserId=\(userId)&Limit=16&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=BasicSyncInfo,Overview,PrimaryImageAspectRatio,MediaSources,MediaStreams,Genres,DateCreated"
        let primary = await fetchItemsWithResult(path: primaryPath, stamp: stamp)
        if primary.failure?.diagnosticCode == "HTTP-400" {
            let fallbackPath = "/Shows/NextUp?UserId=\(userId)&Limit=16"
            return await fetchItemsWithResult(path: fallbackPath, stamp: stamp)
        }
        return primary
    }

    // MARK: - Paginated Library Browsing (Distinguishes Failure vs Empty!)

    func fetchLibraryPageResult(
        parentId: String? = nil,
        includeItemTypes: String? = nil,
        personId: String? = nil,
        sortBy: String = "DateCreated,SortName",
        sortOrder: String = "Descending",
        isFavorite: Bool = false,
        watchedFilter: Bool? = nil,
        genre: String? = nil,
        startIndex: Int = 0,
        limit: Int = 36,
        stamp: SessionStamp? = nil
    ) async -> (items: [EmbyItem], total: Int, failure: NetworkFailure?) {
        let effectiveStamp = stamp ?? currentSessionStamp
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
        let outcome = await fetchItemsWithResult(path: "/Users/\(userId)/Items?\(query)", stamp: effectiveStamp)
        return (outcome.items, outcome.total, outcome.failure)
    }

    func fetchGenres(parentId: String?, includeItemTypes: String?, stamp: SessionStamp? = nil) async -> [String] {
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
        let items = await fetchItems(path: "/Genres?\(query)", stamp: stamp ?? currentSessionStamp)
        return items.map(\.Name).filter { !$0.isEmpty }
    }

    // MARK: - Item Details, Seasons, Episodes, Similar & Search

    func fetchItemDetail(itemId: String, stamp: SessionStamp? = nil) async -> EmbyItem? {
        let effectiveStamp = stamp ?? currentSessionStamp
        guard let effectiveStamp, isCurrentSession(effectiveStamp),
              let url = endpointURL("/Users/\(userId)/Items/\(itemId)") else { return nil }
        var req = URLRequest(url: url)
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        do {
            let (data, res) = try await session.data(for: req)
            guard !Task.isCancelled, isCurrentSession(effectiveStamp) else { return nil }
            if let http = res as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return nil }
            let decoded = try JSONDecoder().decode(EmbyItem.self, from: data)
            applyAuthoritativeItemUserData(decoded, stamp: effectiveStamp)
            let overlaid = overlayLiveUserData(on: decoded)
            movieDetailMemoryCache[overlaid.Id] = overlaid
            return overlaid
        } catch {
            return nil
        }
    }

    func fetchSeasons(seriesId: String, stamp: SessionStamp? = nil) async -> [EmbyItem] {
        await fetchItems(
            path: "/Shows/\(seriesId)/Seasons?UserId=\(userId)&Fields=Overview,PrimaryImageAspectRatio",
            stamp: stamp ?? currentSessionStamp
        )
    }

    func fetchEpisodes(seriesId: String, seasonId: String? = nil, stamp: SessionStamp? = nil) async -> [EmbyItem] {
        let res = await fetchEpisodesResult(seriesId: seriesId, seasonId: seasonId, stamp: stamp)
        return res.items
    }

    func fetchEpisodesResult(
        seriesId: String,
        seasonId: String? = nil,
        stamp: SessionStamp? = nil
    ) async -> (items: [EmbyItem], failure: NetworkFailure?) {
        var path = "/Shows/\(seriesId)/Episodes?UserId=\(userId)&Fields=\(standardItemFields)"
        if let seasonId, !seasonId.isEmpty {
            path += "&SeasonId=\(seasonId)"
        }
        let outcome = await fetchItemsWithResult(path: path, stamp: stamp ?? currentSessionStamp)
        return (outcome.items.map { overlayLiveUserData(on: $0) }, outcome.failure)
    }

    func fetchSimilar(itemId: String, stamp: SessionStamp? = nil) async -> [EmbyItem] {
        await fetchItems(
            path: "/Items/\(itemId)/Similar?UserId=\(userId)&Limit=14&Fields=Overview,PrimaryImageAspectRatio,ProductionYear,CommunityRating",
            stamp: stamp ?? currentSessionStamp
        )
    }

    func fetchCollectionItems(boxSetId: String, stamp: SessionStamp? = nil) async -> [EmbyItem] {
        let path = "/Users/\(userId)/Items?ParentId=\(boxSetId)&SortBy=ProductionYear,PremiereDate,SortName&SortOrder=Ascending&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)"
        let children = await fetchItems(path: path, stamp: stamp ?? currentSessionStamp)
        return children.map { overlayLiveUserData(on: $0) }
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

    func searchResult(query: String, stamp: SessionStamp? = nil) async -> (items: [EmbyItem], failure: NetworkFailure?) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], nil) }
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
        let outcome = await fetchItemsWithResult(path: "/Users/\(userId)/Items?\(q)", stamp: stamp ?? currentSessionStamp)
        return (outcome.items.filter { $0.itemType != "CollectionFolder" }, outcome.failure)
    }

    func search(query: String) async -> [EmbyItem] {
        await searchResult(query: query).items
    }

    // MARK: - Artwork URL Builders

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

    func searchServerRemoteSubtitles(itemId: String, language: String, mediaSourceId: String?, stamp: SessionStamp? = nil) async -> [RemoteSubtitleResult] {
        let effectiveStamp = stamp ?? currentSessionStamp
        guard let effectiveStamp, isCurrentSession(effectiveStamp) else { return [] }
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
              !Task.isCancelled,
              isCurrentSession(effectiveStamp),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let list = try? JSONDecoder().decode([RemoteSubtitleResult].self, from: data) else {
            return []
        }
        return list.filter { !$0.Id.isEmpty && !$0.Name.isEmpty }
    }

    func downloadServerRemoteSubtitle(itemId: String, subtitleId: String, stamp: SessionStamp? = nil) async -> Bool {
        let effectiveStamp = stamp ?? currentSessionStamp
        guard let effectiveStamp, isCurrentSession(effectiveStamp),
              let encodedSubId = subtitleId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = endpointURL("/Items/\(itemId)/RemoteSearch/Subtitles/\(encodedSubId)") else {
            return false
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 14.0
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (_, res) = try? await session.data(for: req),
              isCurrentSession(effectiveStamp),
              let http = res as? HTTPURLResponse else {
            return false
        }
        return (200...299).contains(http.statusCode)
    }

    // MARK: - Internal Item Fetch Helpers

    func fetchItems(path: String, stamp: SessionStamp? = nil) async -> [EmbyItem] {
        await fetchItemsWithResult(path: path, stamp: stamp).items
    }

    func fetchItemsWithStatus(path: String, stamp: SessionStamp? = nil) async -> (items: [EmbyItem], total: Int, didSucceed: Bool) {
        let res = await fetchItemsWithResult(path: path, stamp: stamp)
        return (res.items, res.total, res.didSucceed)
    }

    func fetchItemsWithResult(
        path: String,
        stamp: SessionStamp? = nil
    ) async -> (items: [EmbyItem], total: Int, didSucceed: Bool, failure: NetworkFailure?) {
        let effectiveStamp = stamp ?? currentSessionStamp
        guard let effectiveStamp, isCurrentSession(effectiveStamp) else {
            return ([], 0, false, NetworkFailure(kind: .cancelled, userMessage: "", diagnosticCode: "STALE-SESSION"))
        }
        guard let url = endpointURL(path) else {
            DiagnosticsLogger.shared.record(category: "network", route: path, outcome: "bad-url", isError: true)
            return ([], 0, false, NetworkFailure(kind: .other(nil, "Invalid URL"), userMessage: "请求地址无效", diagnosticCode: "BAD-URL"))
        }
        var req = URLRequest(url: url)
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }

        let startedAt = CFAbsoluteTimeGetCurrent()
        do {
            let (data, res) = try await session.data(for: req)
            let durMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            guard !Task.isCancelled, isCurrentSession(effectiveStamp) else {
                return ([], 0, false, NetworkFailure(kind: .cancelled, userMessage: "", diagnosticCode: "CANCELLED"))
            }
            if let http = res as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let failure = NetworkSessionFactory.classifyHTTPStatus(http.statusCode)
                DiagnosticsLogger.shared.record(
                    category: "network",
                    route: path,
                    statusCode: http.statusCode,
                    durationMs: durMs,
                    outcome: failure.diagnosticCode ?? "HTTP-\(http.statusCode)",
                    isError: true
                )
                if http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 429 {
                    self.errorMessage = failure.userMessage
                }
                return ([], 0, false, failure)
            }
            let statusCode = (res as? HTTPURLResponse)?.statusCode
            if let wrapped = try? JSONDecoder().decode(EmbyItemsResponse.self, from: data) {
                DiagnosticsLogger.shared.record(category: "network", route: path, statusCode: statusCode, durationMs: durMs, outcome: "ok")
                harvestPositiveUserData(from: wrapped.Items, stamp: effectiveStamp)
                let overlaid = wrapped.Items.map { overlayLiveUserData(on: $0) }
                return (overlaid, wrapped.TotalRecordCount ?? overlaid.count, true, nil)
            }
            if let array = try? JSONDecoder().decode([EmbyItem].self, from: data) {
                DiagnosticsLogger.shared.record(category: "network", route: path, statusCode: statusCode, durationMs: durMs, outcome: "ok")
                harvestPositiveUserData(from: array, stamp: effectiveStamp)
                let overlaid = array.map { overlayLiveUserData(on: $0) }
                return (overlaid, overlaid.count, true, nil)
            }
            DiagnosticsLogger.shared.record(category: "network", route: path, statusCode: statusCode, durationMs: durMs, outcome: "decode-error", isError: true)
            return ([], 0, false, NetworkFailure(kind: .decoding("Invalid JSON"), userMessage: "服务器响应格式异常，请稍后重试", diagnosticCode: "DECODE"))
        } catch {
            let durMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            let failure = NetworkSessionFactory.classifyError(error, serverURL: activeServerOriginURL)
            if failure.kind != .cancelled {
                DiagnosticsLogger.shared.record(category: "network", route: path, durationMs: durMs, outcome: failure.diagnosticCode ?? "network-error", isError: true)
            }
            return ([], 0, false, failure)
        }
    }
}
