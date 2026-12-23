import Foundation
import SwiftUI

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

    // Authoritative cross-view UserData overlay sets & franchise caches (managed in EmbyService+*.swift extensions)
    @Published var favoriteItemIds: Set<String> = []
    @Published var playedItemIds: Set<String> = []
    var explicitlyUnfavoritedIds: Set<String> = []
    var explicitlyUnplayedIds: Set<String> = []
    var verifiedUserDataIds: Set<String> = []
    var inFlightUserDataProbeIds: Set<String> = []
    var pendingViewportProbeIds: [String] = []
    var viewportProbeWorkerTask: Task<Void, Never>?
    private var homeSnapshotWriteTask: Task<Void, Never>? = nil
    var movieDetailMemoryCache: [String: EmbyItem] = [:]
    var franchiseCollectionCache: [String: (title: String, items: [EmbyItem])] = [:]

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
    let session: URLSession
    let standardItemFields = "Overview,OriginalTitle,ProviderIds,Chapters,PrimaryImageAspectRatio,MediaSources,MediaStreams,Genres,CommunityRating,OfficialRating,ProductionYear,DateCreated,PremiereDate,Taglines,BackdropImageTags,ParentBackdropImageTags,ParentLogoImageTag,SeriesPrimaryImageTag"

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
            "User-Agent": "Lutra/1.3.1 (Macintosh; arm64)"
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
                let saved = KeychainStore.saveToken(prof.accessToken, for: prof.id)
                if !saved {
                    fputs("[EmbyService] Keychain save failed for profile \(prof.id); refusing plaintext UserDefaults fallback\n", stderr)
                }
                copy.accessToken = ""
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
        localPlaybackSnapshots.removeAll()
        errorMessage = nil
        explicitlyUnfavoritedIds.removeAll()
        explicitlyUnplayedIds.removeAll()
        verifiedUserDataIds.removeAll()
        inFlightUserDataProbeIds.removeAll()
        viewportProbeWorkerTask?.cancel()
        viewportProbeWorkerTask = nil
        pendingViewportProbeIds.removeAll()
        movieDetailMemoryCache.removeAll()
        franchiseCollectionCache.removeAll()
        loadKnownUserDataSets(for: profile.id)
        persistProfiles()
        loadCachedHomeSnapshot(for: profile.id)
    }

    // MARK: - Local SWR Home Snapshot Cache (< 15ms Cold Launch)

    static func homeSnapshotFileURL(for profileId: String) -> URL? {
        #if os(tvOS)
        guard let baseDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        #else
        guard let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        #endif
        let cacheDir = baseDir.appendingPathComponent("Lutra/HomeCache", isDirectory: true)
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

    func persistCurrentHomeSnapshot(for profileId: String) {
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
        homeSnapshotWriteTask?.cancel()
        homeSnapshotWriteTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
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

    func loadHiddenResumeIds() -> Set<String> {
        let arr = UserDefaults.standard.stringArray(forKey: hiddenResumeStorageKey) ?? []
        return Set(arr)
    }

    func markHiddenFromResume(_ itemId: String) {
        var current = loadHiddenResumeIds()
        current.insert(itemId)
        UserDefaults.standard.set(Array(current), forKey: hiddenResumeStorageKey)
    }

    func unmarkHiddenFromResume(_ itemId: String) {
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
        localPlaybackSnapshots = [:]
        errorMessage = nil
        explicitlyUnfavoritedIds = []
        explicitlyUnplayedIds = []
        verifiedUserDataIds = []
        inFlightUserDataProbeIds = []
        viewportProbeWorkerTask?.cancel()
        viewportProbeWorkerTask = nil
        pendingViewportProbeIds = []
        movieDetailMemoryCache = [:]
        franchiseCollectionCache = [:]
        UserDefaults.standard.removeObject(forKey: "emby_active_profile_id")
    }

    // MARK: - URL & Headers Construction

    static func normalizeServerURL(_ raw: String) -> String {
        var str = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !str.isEmpty else { return "" }
        if !str.lowercased().hasPrefix("http://") && !str.lowercased().hasPrefix("https://") {
            let hostPart = str.split(separator: "/").first.map(String.init)?.split(separator: ":").first.map(String.init)?.lowercased() ?? str.lowercased()
            let isRFC1918_172: Bool = {
                let parts = hostPart.split(separator: ".")
                guard parts.count == 4, parts[0] == "172", let second = Int(parts[1]) else { return false }
                return (16...31).contains(second)
            }()
            let isLocalIP = hostPart.hasPrefix("192.168.") || hostPart.hasPrefix("10.") || hostPart.hasPrefix("127.") || hostPart == "localhost" || isRFC1918_172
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
        #if os(tvOS)
        let deviceName = "Apple TV"
        #else
        let deviceName = "Mac"
        #endif
        let base = "MediaBrowser Client=\"CineTV\", Device=\"\(deviceName)\", DeviceId=\"\(deviceId)\", Version=\"1.0.0\""
        if accessToken.isEmpty {
            return base
        }
        return "\(base), Token=\"\(accessToken)\""
    }

    var standardHeaders: [String: String] {
        #if os(tvOS)
        let ua = "LutraTV/1.3.1 (AppleTV; arm64)"
        #else
        let ua = "Lutra/1.3.1 (Macintosh; arm64)"
        #endif
        var h: [String: String] = [
            "X-Emby-Authorization": clientAuthHeaderValue,
            "Accept": "application/json",
            "User-Agent": ua
        ]
        if !accessToken.isEmpty {
            h["X-Emby-Token"] = accessToken
        }
        return h
    }

    var redirectSafeStreamHeaders: [String: String] {
        #if os(tvOS)
        ["User-Agent": "LutraTV/1.3.1 (AppleTV; arm64)"]
        #else
        ["User-Agent": "Lutra/1.3.1 (Macintosh; arm64)"]
        #endif
    }

    nonisolated static func redactSensitiveTokens(in raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        return raw
            .replacingOccurrences(of: "(?i)api_key=[^&\\s\"')]+", with: "api_key=[REDACTED]", options: .regularExpression)
            .replacingOccurrences(of: "(?i)token=\"[^\"]+\"", with: "Token=\"[REDACTED]\"", options: .regularExpression)
            .replacingOccurrences(of: "(?i)(X-Emby-Token|X-MediaBrowser-Token)\\s*[:=]\\s*[^\\s,;\"')]+", with: "$1: [REDACTED]", options: .regularExpression)
    }

    func endpointURL(_ path: String, baseOverride: String? = nil, prefixOverride: String? = nil) -> URL? {
        let base = baseOverride ?? cleanBaseURL
        let prefix = prefixOverride ?? apiPrefix
        guard !base.isEmpty else { return nil }
        let lowerPath = path.lowercased()
        if lowerPath.hasPrefix("http://") || lowerPath.hasPrefix("https://") {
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
                        continue
                    }
                    if !(200...299).contains(http.statusCode) {
                        lastError = describeHTTPError(statusCode: http.statusCode)
                        break
                    }
                }

                let auth = try JSONDecoder().decode(EmbyAuthResponse.self, from: data)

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
        let requestProfileId = activeProfileId
        isLoadingHome = true
        errorMessage = nil
        defer { if activeProfileId == requestProfileId { isLoadingHome = false } }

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

        guard activeProfileId == requestProfileId, !Task.isCancelled else { return }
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
        return eps.map { overlayLiveUserData(on: $0) }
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

    // MARK: - Artwork URL Builders (Apple TV / Infuse Multi-Aspect Artwork)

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

    // MARK: - Internal Item Fetch Helpers

    func fetchItems(path: String) async -> [EmbyItem] {
        await fetchItemsWithCount(path: path).items
    }

    func fetchItemsWithCount(path: String) async -> (items: [EmbyItem], total: Int) {
        let res = await fetchItemsWithStatus(path: path)
        return (res.items, res.total)
    }

    func fetchItemsWithStatus(path: String) async -> (items: [EmbyItem], total: Int, didSucceed: Bool) {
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
}
