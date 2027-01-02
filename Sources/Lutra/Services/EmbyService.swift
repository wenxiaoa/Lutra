import Foundation
import SwiftUI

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
    /// Persistent credential / Keychain warning that is NOT cleared by routine Home refreshes.
    @Published var credentialWarning: String?

    // Zero-latency local playback progress cache + library/favorites customization revision counters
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
    var pendingViewportProbeIds: [String] = []
    var viewportProbeWorkerTask: Task<Void, Never>?
    var favoriteActionSequence: [String: UInt64] = [:]
    var confirmedFavoriteBaseline: [String: (wasFavorite: Bool, wasExplicitUnfav: Bool, cachedItem: EmbyItem?)] = [:]
    var inFlightFavoriteCount: [String: Int] = [:]
    var latestConfirmedFavoriteSeq: [String: UInt64] = [:]
    var latestFailedFavoriteSeq: [String: UInt64] = [:]
    var favoriteMutationVersion: UInt64 = 0
    var favoriteItemMutationVersion: [String: UInt64] = [:]
    var fullFavoritesReadSeq: UInt64 = 0
    var latestCompletedFullFavoritesReadSeq: UInt64 = 0

    var playedActionSequence: [String: UInt64] = [:]
    var confirmedPlayedBaseline: [String: ConfirmedPlayedBaseline] = [:]
    var inFlightPlayedCount: [String: Int] = [:]
    var latestConfirmedPlayedSeq: [String: UInt64] = [:]
    var latestFailedPlayedSeq: [String: UInt64] = [:]
    var seasonEpisodeRegistry: [String: [String]] = [:]
    var episodeToSeasonIds: [String: Set<String>] = [:]
    static let maxMovieDetailCacheCount = 120
    static let maxFranchiseCacheCount = 60
    var movieDetailMemoryCache: [String: EmbyItem] = [:]
    private var movieDetailCacheOrder: [String] = []
    var franchiseCollectionCache: [String: (title: String, items: [EmbyItem])] = [:]
    private var franchiseCacheOrder: [String] = []

    func storeMovieDetailInCache(_ item: EmbyItem) {
        if movieDetailMemoryCache[item.Id] != nil {
            movieDetailCacheOrder.removeAll { $0 == item.Id }
        }
        movieDetailMemoryCache[item.Id] = item
        movieDetailCacheOrder.append(item.Id)
        while movieDetailCacheOrder.count > Self.maxMovieDetailCacheCount {
            let evicted = movieDetailCacheOrder.removeFirst()
            movieDetailMemoryCache.removeValue(forKey: evicted)
        }
    }

    func storeFranchiseInCache(_ entry: (title: String, items: [EmbyItem]), for itemIds: [String]) {
        for id in itemIds {
            if franchiseCollectionCache[id] != nil {
                franchiseCacheOrder.removeAll { $0 == id }
            }
            franchiseCollectionCache[id] = entry
            franchiseCacheOrder.append(id)
        }
        while franchiseCacheOrder.count > Self.maxFranchiseCacheCount {
            let evicted = franchiseCacheOrder.removeFirst()
            franchiseCollectionCache.removeValue(forKey: evicted)
        }
    }

    private func clearMemoryCaches() {
        movieDetailMemoryCache.removeAll()
        movieDetailCacheOrder.removeAll()
        franchiseCollectionCache.removeAll()
        franchiseCacheOrder.removeAll()
    }

    // Session boundary & concurrency guards
    private var sessionEpoch: UInt64 = 0
    private var homeFetchGeneration: UInt64 = 0
    private var snapshotSequence: UInt64 = 0
    private var activeLoginAttemptId: UUID?
    let snapshotStore = HomeSnapshotStore()

    func nextSnapshotSequence() -> UInt64 {
        snapshotSequence &+= 1
        return snapshotSequence
    }

    // Injected dependencies (default to production singletons for runtime use; isolated in LutraTests)
    let defaults: UserDefaults
    let credentialStore: CredentialStoring
    let snapshotDirectoryOverride: URL?
    let protocolClasses: [AnyClass]?
    let imagePipeline: ImagePipeline
    let subtitleService: OnlineSubtitleService
    let seriesMemory: SeriesPlaybackMemoryStore

    // Storage keys
    private static let savedProfilesKey = "emby_saved_profiles_v1"
    private static let activeProfileStorageKey = "emby_active_profile_id"
    private static let explicitLogoutStorageKey = "emby_explicit_logout_v1"
    private static let deviceIdStorageKey = "emby_device_id"
    private static let enginePrefStorageKey = "emby_engine_pref"

    // Graceful termination & tvOS background-pause hook for active playback session
    struct ActivePlaybackSessionHook {
        let item: EmbyItem
        let mediaSourceId: String?
        let playSessionId: String?
        let stamp: SessionStamp?
        let playMethod: EmbyPlayMethod
        let hasReportedStart: () -> Bool
        let currentPositionProvider: () -> (seconds: Double, duration: Double)
        let pauseForBackground: (() -> Void)?
        let engineShutdown: () -> Void

        init(
            item: EmbyItem,
            mediaSourceId: String?,
            playSessionId: String?,
            stamp: SessionStamp? = nil,
            playMethod: EmbyPlayMethod = .directPlay,
            hasReportedStart: @escaping () -> Bool,
            currentPositionProvider: @escaping () -> (seconds: Double, duration: Double),
            pauseForBackground: (() -> Void)? = nil,
            engineShutdown: @escaping () -> Void
        ) {
            self.item = item
            self.mediaSourceId = mediaSourceId
            self.playSessionId = playSessionId
            self.stamp = stamp
            self.playMethod = playMethod
            self.hasReportedStart = hasReportedStart
            self.currentPositionProvider = currentPositionProvider
            self.pauseForBackground = pauseForBackground
            self.engineShutdown = engineShutdown
        }
    }
    var activeSessionHook: ActivePlaybackSessionHook?

    // Preferences
    @Published var enginePreference: PlayerEnginePreference {
        didSet { defaults.set(enginePreference.rawValue, forKey: Self.enginePrefStorageKey) }
    }

    let deviceId: String
    private(set) var activeProxy: ProxyEndpoint?
    private(set) var session: URLSession
    private(set) var metadataSession: URLSession

    let standardItemFields = "Overview,OriginalTitle,ProviderIds,Chapters,PrimaryImageAspectRatio,MediaSources,MediaStreams,Genres,CommunityRating,OfficialRating,ProductionYear,DateCreated,PremiereDate,Taglines,BackdropImageTags,ParentBackdropImageTags,ParentLogoImageTag,SeriesPrimaryImageTag"

    var isLoggedIn: Bool {
        !accessToken.isEmpty && !userId.isEmpty && !serverURL.isEmpty
    }

    var activeProfile: SavedServerProfile? {
        guard let id = activeProfileId else { return nil }
        return savedServers.first(where: { $0.id == id })
    }

    init(
        defaults: UserDefaults = .standard,
        credentialStore: CredentialStoring = SystemCredentialStore(),
        snapshotDirectory: URL? = nil,
        protocolClasses: [AnyClass]? = nil,
        imagePipeline: ImagePipeline = .shared,
        subtitleService: OnlineSubtitleService? = nil,
        seriesMemory: SeriesPlaybackMemoryStore? = nil,
        autoRestore: Bool = true
    ) {
        self.defaults = defaults
        self.credentialStore = credentialStore
        self.snapshotDirectoryOverride = snapshotDirectory
        self.protocolClasses = protocolClasses
        self.imagePipeline = imagePipeline
        self.subtitleService = subtitleService ?? .shared
        self.seriesMemory = seriesMemory ?? .shared

        if defaults === UserDefaults.standard {
            Self.migrateLegacyDefaultsIfNeeded()
        }

        if let savedDevice = defaults.string(forKey: Self.deviceIdStorageKey), !savedDevice.isEmpty {
            self.deviceId = savedDevice
        } else {
            let newId = UUID().uuidString.lowercased()
            defaults.set(newId, forKey: Self.deviceIdStorageKey)
            self.deviceId = newId
        }

        self.enginePreference = PlayerEnginePreference(
            rawValue: defaults.string(forKey: Self.enginePrefStorageKey) ?? ""
        ) ?? .universalMetal

        let savedProxy = NetworkSessionFactory.loadSavedProxy(from: defaults)
        self.activeProxy = savedProxy

        if let apiSession = try? NetworkSessionFactory.make(.api, proxy: savedProxy, protocolClasses: protocolClasses) {
            self.session = apiSession
        } else {
            let fallback = URLSessionConfiguration.default
            fallback.protocolClasses = protocolClasses
            self.session = URLSession(configuration: fallback)
        }

        if let metaSession = try? NetworkSessionFactory.make(.metadata, proxy: savedProxy, protocolClasses: protocolClasses) {
            self.metadataSession = metaSession
        } else {
            let fallback = URLSessionConfiguration.ephemeral
            fallback.protocolClasses = protocolClasses
            self.metadataSession = URLSession(configuration: fallback)
        }

        if autoRestore {
            loadSavedProfiles()
        }
    }

    // MARK: - Account / Session Boundary API

    func currentStamp() -> SessionStamp? {
        guard let pid = activeProfileId, !pid.isEmpty else { return nil }
        return SessionStamp(profileID: pid, epoch: sessionEpoch)
    }

    func isCurrent(_ stamp: SessionStamp) -> Bool {
        activeProfileId == stamp.profileID && sessionEpoch == stamp.epoch
    }

    func invalidateSession() {
        sessionEpoch &+= 1
        homeFetchGeneration &+= 1
        activeLoginAttemptId = nil
        isLoadingHome = false
        viewportProbeWorkerTask?.cancel()
        viewportProbeWorkerTask = nil
        pendingViewportProbeIds.removeAll()
        inFlightUserDataProbeIds.removeAll()
        if let pid = activeProfileId {
            let seq = nextSnapshotSequence()
            Task { [snapshotStore] in
                await snapshotStore.cancelPendingWrites(for: pid, sequence: seq)
            }
        }
    }

    // MARK: - Unified Manual Proxy Hot-Switch (Atomic Build Before Swap)

    @discardableResult
    func updateManualProxy(_ raw: String, invalidateImmediately: Bool = true) throws -> ProxyEndpoint? {
        let parsed = try ProxyEndpoint.parse(raw)

        // Build ALL sessions first so a failure never leaves subsystems split across two proxy configs.
        let newApiSession = try NetworkSessionFactory.make(.api, proxy: parsed, protocolClasses: protocolClasses)
        let newMetaSession = try NetworkSessionFactory.make(.metadata, proxy: parsed, protocolClasses: protocolClasses)
        let newImageSession = try imagePipeline.makeSession(for: parsed)
        let newSubtitleSession = try subtitleService.makeSession(for: parsed)
        let newBifSession = try NetworkSessionFactory.make(.bif, proxy: parsed, protocolClasses: protocolClasses)

        // Persist validated value only after every session builds cleanly.
        _ = try NetworkSessionFactory.saveProxyRaw(raw, to: defaults)
        self.activeProxy = parsed

        let oldApiSession = self.session
        let oldMetaSession = self.metadataSession
        self.session = newApiSession
        self.metadataSession = newMetaSession

        imagePipeline.replaceSession(newImageSession, invalidateImmediately: invalidateImmediately)
        subtitleService.replaceSession(newSubtitleSession, invalidateImmediately: invalidateImmediately)
        TrickplayController.replaceSharedBIFSession(newBifSession, invalidateImmediately: invalidateImmediately)

        if invalidateImmediately {
            oldApiSession.invalidateAndCancel()
            oldMetaSession.invalidateAndCancel()
        } else {
            oldApiSession.finishTasksAndInvalidate()
            oldMetaSession.finishTasksAndInvalidate()
        }

        return parsed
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
        var shouldResaveProfiles = false

        if let data = defaults.data(forKey: Self.savedProfilesKey),
           var decoded = try? JSONDecoder().decode([SavedServerProfile].self, from: data) {
            for idx in decoded.indices {
                let pid = decoded[idx].id
                let legacyPlaintext = decoded[idx].accessToken
                switch credentialStore.readTokenResult(for: pid) {
                case .found(let kcToken):
                    if !legacyPlaintext.isEmpty {
                        didMigratePlaintextTokens = true
                        shouldResaveProfiles = true
                    }
                    decoded[idx].accessToken = kcToken
                case .notFound:
                    if !legacyPlaintext.isEmpty {
                        let status = credentialStore.saveToken(legacyPlaintext, for: pid)
                        if status == errSecSuccess {
                            didMigratePlaintextTokens = true
                            shouldResaveProfiles = true
                        } else {
                            // Refuse to mark migration complete or write plaintext back; keep in-memory for this run.
                            credentialWarning = KeychainStore.userFacingWarning(action: "迁移保存服务器凭据", status: status)
                        }
                    }
                case .failure(let status):
                    // Read failure must NOT delete the profile or overwrite stored credentials.
                    credentialWarning = KeychainStore.userFacingWarning(action: "读取钥匙串凭据", status: status)
                }
            }
            self.savedServers = decoded
        }

        if didMigratePlaintextTokens && shouldResaveProfiles {
            persistProfiles()
        }

        // Respect explicit logout before checking active profile ID or legacy first-profile fallback.
        let explicitLogout = defaults.bool(forKey: Self.explicitLogoutStorageKey)
        guard !explicitLogout else {
            return
        }

        let lastActiveId = defaults.string(forKey: Self.activeProfileStorageKey)
        if let id = lastActiveId, let prof = savedServers.first(where: { $0.id == id }) {
            if !prof.accessToken.isEmpty {
                applyProfile(prof, userInitiated: false)
            }
        }
    }

    private func persistProfiles() {
        var scrubbedForDefaults: [SavedServerProfile] = []
        scrubbedForDefaults.reserveCapacity(savedServers.count)

        var lastSaveFailure: OSStatus? = nil

        for prof in savedServers {
            var copy = prof
            if !prof.accessToken.isEmpty {
                let status = credentialStore.saveToken(prof.accessToken, for: prof.id)
                if status != errSecSuccess {
                    lastSaveFailure = status
                    fputs("[EmbyService] Keychain save failed (OSStatus \(status)); refusing plaintext UserDefaults fallback\n", stderr)
                }
                copy.accessToken = ""
            } else {
                // Always scrub token field from UserDefaults regardless of Keychain state.
                copy.accessToken = ""
            }
            scrubbedForDefaults.append(copy)
        }

        if let failure = lastSaveFailure {
            credentialWarning = KeychainStore.userFacingWarning(action: "保存服务器凭据", status: failure)
        } else if lastSaveFailure == nil, !savedServers.isEmpty, savedServers.contains(where: { !$0.accessToken.isEmpty }) {
            credentialWarning = nil
        }

        if let data = try? JSONEncoder().encode(scrubbedForDefaults) {
            defaults.set(data, forKey: Self.savedProfilesKey)
        }
        if let activeProfileId {
            defaults.set(activeProfileId, forKey: Self.activeProfileStorageKey)
        } else {
            defaults.removeObject(forKey: Self.activeProfileStorageKey)
        }
    }

    @discardableResult
    func applyProfile(_ profile: SavedServerProfile, userInitiated: Bool = true) -> Bool {
        let resolvedToken: String
        if !profile.accessToken.isEmpty {
            resolvedToken = profile.accessToken
        } else {
            switch credentialStore.readTokenResult(for: profile.id) {
            case .found(let token):
                resolvedToken = token
            case .notFound:
                resolvedToken = ""
            case .failure(let status):
                credentialWarning = KeychainStore.userFacingWarning(action: "读取钥匙串凭据", status: status)
                resolvedToken = ""
            }
        }

        guard !resolvedToken.isEmpty else {
            if userInitiated {
                errorMessage = "该服务器缺少有效登录凭据，请重新输入密码登录"
            }
            return false
        }

        invalidateSession()

        self.activeProfileId = profile.id
        self.serverURL = profile.activeURL
        self.apiPrefix = profile.apiPrefix
        self.serverName = profile.name
        self.userId = profile.userId
        self.username = profile.username
        self.accessToken = resolvedToken

        if let idx = savedServers.firstIndex(where: { $0.id == profile.id }),
           savedServers[idx].accessToken != resolvedToken {
            savedServers[idx].accessToken = resolvedToken
        }

        if userInitiated {
            defaults.set(false, forKey: Self.explicitLogoutStorageKey)
        }

        libraries = []
        resumeItems = []
        nextUpItems = []
        latestMovies = []
        latestShows = []
        librarySections = []
        cachedFavoriteItems = []
        localPlaybackSnapshots.removeAll()
        errorMessage = nil
        explicitlyUnfavoritedIds.removeAll()
        explicitlyUnplayedIds.removeAll()
        verifiedUserDataIds.removeAll()
        inFlightUserDataProbeIds.removeAll()
        pendingViewportProbeIds.removeAll()
        favoriteActionSequence.removeAll()
        confirmedFavoriteBaseline.removeAll()
        inFlightFavoriteCount.removeAll()
        latestConfirmedFavoriteSeq.removeAll()
        latestFailedFavoriteSeq.removeAll()
        favoriteMutationVersion = 0
        favoriteItemMutationVersion.removeAll()
        fullFavoritesReadSeq = 0
        latestCompletedFullFavoritesReadSeq = 0
        homeFetchGeneration &+= 1
        playedActionSequence.removeAll()
        confirmedPlayedBaseline.removeAll()
        inFlightPlayedCount.removeAll()
        latestConfirmedPlayedSeq.removeAll()
        latestFailedPlayedSeq.removeAll()
        seasonEpisodeRegistry.removeAll()
        episodeToSeasonIds.removeAll()
        clearMemoryCaches()
        loadKnownUserDataSets(for: profile.id)
        persistProfiles()
        loadCachedHomeSnapshot(for: profile.id)
        return true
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



    func deleteServerProfile(_ profile: SavedServerProfile) {
        let wasActive = (activeProfileId == profile.id)
        if wasActive {
            invalidateSession()
        }

        let deleteStatus = credentialStore.deleteToken(for: profile.id)
        if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
            credentialWarning = KeychainStore.userFacingWarning(action: "删除钥匙串凭据", status: deleteStatus)
        }

        if let url = homeSnapshotFileURL(for: profile.id) {
            let seq = nextSnapshotSequence()
            Task { [snapshotStore] in
                await snapshotStore.cancelAndDelete(profileID: profile.id, url: url, sequence: seq)
            }
        }
        deleteKnownUserDataSets(for: profile.id)
        defaults.removeObject(forKey: Self.hiddenResumeStorageKey(for: profile.id))
        defaults.removeObject(forKey: Self.hiddenLibrariesKey(for: profile.id))
        defaults.removeObject(forKey: Self.orderedLibrariesKey(for: profile.id))
        subtitleService.clearDownloadedSubtitles(forProfileID: profile.id)
        seriesMemory.clearProfiles(forProfileID: profile.id)

        savedServers.removeAll { $0.id == profile.id }

        if wasActive {
            if let next = savedServers.first(where: {
                !$0.accessToken.isEmpty || credentialStore.readToken(for: $0.id) != nil
            }) {
                applyProfile(next, userInitiated: true)
                Task { await fetchHomeContent(force: true) }
            } else {
                activeProfileId = nil
                persistProfiles()
                logout()
            }
        } else {
            // Deleting an inactive profile must NOT reset or disturb the active session.
            persistProfiles()
        }
    }

    func logout() {
        invalidateSession()
        accessToken = ""
        userId = ""
        serverURL = ""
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
        pendingViewportProbeIds = []
        favoriteActionSequence = [:]
        confirmedFavoriteBaseline = [:]
        inFlightFavoriteCount = [:]
        latestConfirmedFavoriteSeq = [:]
        latestFailedFavoriteSeq = [:]
        favoriteMutationVersion = 0
        favoriteItemMutationVersion = [:]
        fullFavoritesReadSeq = 0
        latestCompletedFullFavoritesReadSeq = 0
        homeFetchGeneration &+= 1
        playedActionSequence = [:]
        confirmedPlayedBaseline = [:]
        inFlightPlayedCount = [:]
        latestConfirmedPlayedSeq = [:]
        latestFailedPlayedSeq = [:]
        seasonEpisodeRegistry = [:]
        episodeToSeasonIds = [:]
        clearMemoryCaches()
        defaults.set(true, forKey: Self.explicitLogoutStorageKey)
        defaults.removeObject(forKey: Self.activeProfileStorageKey)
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
        ClientIdentity.embyAuthorizationHeader(deviceId: deviceId, token: accessToken.isEmpty ? nil : accessToken)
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
        ["User-Agent": ClientIdentity.userAgent]
    }

    private nonisolated static let apiKeyRedactRegex = try? NSRegularExpression(pattern: "(?i)api_key=[^&\\s\"')]+")
    private nonisolated static let tokenRedactRegex = try? NSRegularExpression(pattern: "(?i)token=\"[^\"]+\"")
    private nonisolated static let headerTokenRedactRegex = try? NSRegularExpression(pattern: "(?i)(X-Emby-Token|X-MediaBrowser-Token)\\s*[:=]\\s*[^\\s,;\"')]+")

    nonisolated static func redactSensitiveTokens(in raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var out = raw
        if let r = apiKeyRedactRegex {
            out = r.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "api_key=[REDACTED]")
        }
        if let r = tokenRedactRegex {
            out = r.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "Token=\"[REDACTED]\"")
        }
        if let r = headerTokenRedactRegex {
            out = r.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1: [REDACTED]")
        }
        return out
    }

    /// Converts raw MPV / network / file errors into safe, user-facing Chinese messages
    /// without ever exposing stream URLs, auth query parameters, headers, or local paths.
    nonisolated static func sanitizePlayerErrorMessage(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("401") || lower.contains("403") || lower.contains("unauthorized") || lower.contains("forbidden") {
            return "媒体流访问被拒绝或凭据已失效，请重新登录或切换线路"
        }
        if lower.contains("404") || lower.contains("not found") {
            return "未找到该媒体流，请刷新媒体库后重试"
        }
        if lower.contains("timed out") || lower.contains("timeout") || lower.contains("network") || lower.contains("connection") || lower.contains("dns") || lower.contains("tcp") || lower.contains("tls") || lower.contains("ssl") || lower.contains("http") {
            return "网络连接失败或超时，请检查服务器线路或网络设置"
        }
        if lower.contains("codec") || lower.contains("format") || lower.contains("demux") || lower.contains("unsupported") || lower.contains("unrecognized") {
            return "当前引擎无法解码该视频格式，建议切换至另一播放引擎重试"
        }
        if lower.contains("wid") || lower.contains("metal") || lower.contains("vulkan") || lower.contains("vo") {
            return "视频渲染层初始化失败，请重试或切换渲染管线"
        }
        return "视频播放失败，请稍后重试或切换播放引擎"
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
            return "服务器暂时繁忙（HTTP \(statusCode)），请稍后重试"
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
        let attemptID = UUID()
        activeLoginAttemptId = attemptID
        isAuthenticating = true
        errorMessage = nil
        defer {
            if activeLoginAttemptId == attemptID {
                isAuthenticating = false
            }
        }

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

        let capturedSession = self.session
        let candidatePrefixes = ["/emby", ""]
        var lastError: String = "无法连接到服务器"

        let startedAt = CFAbsoluteTimeGetCurrent()
        for prefix in candidatePrefixes {
            guard activeLoginAttemptId == attemptID, !Task.isCancelled else { return false }
            guard let authURL = endpointURL("/Users/AuthenticateByName", baseOverride: normalizedBase, prefixOverride: prefix) else {
                continue
            }

            var request = URLRequest(url: authURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(ClientIdentity.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(
                ClientIdentity.embyAuthorizationHeader(deviceId: deviceId),
                forHTTPHeaderField: "X-Emby-Authorization"
            )

            let payload: [String: String] = [
                "Username": cleanUser,
                "Pw": password
            ]
            request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

            do {
                let (data, response) = try await capturedSession.data(for: request)
                let durMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
                guard activeLoginAttemptId == attemptID, !Task.isCancelled else { return false }

                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 404 && prefix == "/emby" {
                        DiagnosticsLogger.shared.record(category: "network", route: "/Users/AuthenticateByName", statusCode: 404, durationMs: durMs, outcome: "prefix-miss")
                        continue
                    }
                    if !(200...299).contains(http.statusCode) {
                        DiagnosticsLogger.shared.record(category: "network", route: "/Users/AuthenticateByName", statusCode: http.statusCode, durationMs: durMs, outcome: "HTTP-\(http.statusCode)", isError: true)
                        lastError = describeHTTPError(statusCode: http.statusCode)
                        break
                    }
                }
                DiagnosticsLogger.shared.record(category: "network", route: "/Users/AuthenticateByName", statusCode: (response as? HTTPURLResponse)?.statusCode, durationMs: durMs, outcome: "ok")

                let auth = try JSONDecoder().decode(EmbyAuthResponse.self, from: data)

                var resolvedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                if resolvedName.isEmpty {
                    if let info = await fetchPublicInfo(base: normalizedBase, prefix: prefix, using: capturedSession),
                       let sName = info.ServerName, !sName.isEmpty {
                        resolvedName = sName
                    } else {
                        resolvedName = URL(string: normalizedBase)?.host ?? "Emby 媒体库"
                    }
                }

                guard activeLoginAttemptId == attemptID, !Task.isCancelled else { return false }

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
                    applyProfile(updated, userInitiated: true)
                } else {
                    savedServers.insert(profile, at: 0)
                    applyProfile(profile, userInitiated: true)
                }

                await fetchHomeContent(force: true)
                return true
            } catch {
                let durMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
                guard activeLoginAttemptId == attemptID else { return false }
                DiagnosticsLogger.shared.record(category: "network", route: "/Users/AuthenticateByName", durationMs: durMs, outcome: "network-error", isError: true)
                let cleanDesc = Self.redactSensitiveTokens(in: error.localizedDescription)
                lastError = "网络连接失败：\(cleanDesc)（如使用公益服/海外服，请检查系统代理或节点连接）"
                break
            }
        }

        if activeLoginAttemptId == attemptID {
            errorMessage = lastError
        }
        return false
    }

    private func fetchPublicInfo(base: String, prefix: String, using reqSession: URLSession) async -> EmbyPublicSystemInfo? {
        guard let url = endpointURL("/System/Info/Public", baseOverride: base, prefixOverride: prefix) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue(ClientIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, res) = try? await reqSession.data(for: req),
              let http = res as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        return try? JSONDecoder().decode(EmbyPublicSystemInfo.self, from: data)
    }

    // MARK: - Home Content (Watch Now + Libraries, Direct On-Demand Mode)

    func fetchHomeContent(force: Bool = false) async {
        guard isLoggedIn, let stamp = currentStamp() else { return }
        if isLoadingHome && !force { return }

        homeFetchGeneration &+= 1
        let fetchGen = homeFetchGeneration
        let capturedUserId = self.userId
        isLoadingHome = true
        errorMessage = nil
        defer {
            if isCurrent(stamp) && homeFetchGeneration == fetchGen {
                isLoadingHome = false
            }
        }

        async let viewsTask = fetchItemsWithStatus(path: "/Users/\(capturedUserId)/Views", stamp: stamp)
        async let favoritesTask: Void = syncFavoritesRegistryFromServer()
        async let resumeTask = fetchItemsWithStatus(
            path: "/Users/\(capturedUserId)/Items/Resume?Limit=16&Recursive=true&MediaTypes=Video&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)",
            stamp: stamp
        )
        async let nextUpTask = fetchNextUpResult(userId: capturedUserId, stamp: stamp)

        let viewsOutcome = await viewsTask
        _ = await favoritesTask
        let resumeOutcome = await resumeTask
        let nextUpOutcome = await nextUpTask
        guard isCurrent(stamp), homeFetchGeneration == fetchGen, !Task.isCancelled else { return }

        let mergedContinue = mergeContinueWatchingRails(
            resumeOutcome: resumeOutcome,
            nextUpOutcome: nextUpOutcome
        )

        let existingSectionsById = Dictionary(uniqueKeysWithValues: self.librarySections.map { ($0.library.Id, $0.items) })
        let orderedViews: [EmbyItem]
        let enabledViews: [EmbyItem]
        let sections: [(library: EmbyItem, items: [EmbyItem])]
        var anyLibrarySectionSucceeded = false

        if viewsOutcome.didSucceed {
            let fetchedViews = viewsOutcome.items
            orderedViews = sortLibrariesByUserOrder(fetchedViews)
            let hiddenLibs = loadHiddenLibraryIds()
            enabledViews = orderedViews.filter { !hiddenLibs.contains($0.Id) }

            let curatedViews: [EmbyItem] = {
                let nonAggregate = enabledViews.filter { !$0.Name.hasPrefix("全部") }
                return nonAggregate.isEmpty ? enabledViews : nonAggregate
            }()

            let targetLibs = Array(curatedViews.prefix(12))
            var indexedSections: [(Int, EmbyItem, [EmbyItem])] = []
            await withTaskGroup(of: (Int, EmbyItem, [EmbyItem], Bool).self) { group in
                for (index, lib) in targetLibs.enumerated() {
                    group.addTask { [weak self] in
                        guard let self else { return (index, lib, [], false) }
                        let outcome = await self.fetchItemsWithStatus(
                            path: "/Users/\(capturedUserId)/Items/Latest?ParentId=\(lib.Id)&Limit=16&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(self.standardItemFields)",
                            stamp: stamp
                        )
                        return (index, lib, outcome.items, outcome.didSucceed)
                    }
                }
                for await entry in group {
                    if entry.3 {
                        anyLibrarySectionSucceeded = true
                        if !entry.2.isEmpty {
                            indexedSections.append((entry.0, entry.1, entry.2))
                        }
                    } else if let prev = existingSectionsById[entry.1.Id], !prev.isEmpty {
                        indexedSections.append((entry.0, entry.1, prev))
                    }
                }
            }
            guard isCurrent(stamp), homeFetchGeneration == fetchGen, !Task.isCancelled else { return }

            sections = indexedSections
                .sorted { $0.0 < $1.0 }
                .map { (library: $0.1, items: $0.2.map { self.overlayLiveUserData(on: $0) }) }
        } else {
            orderedViews = self.libraries
            enabledViews = []
            sections = self.librarySections
        }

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
        var shouldUpdateMovies = false
        var shouldUpdateShows = false
        var fallbackMoviesSucceeded = false
        var fallbackShowsSucceeded = false

        if viewsOutcome.didSucceed && !viewsOutcome.items.isEmpty && enabledViews.isEmpty {
            // User explicitly hid all libraries — honor that choice instead of falling back to global items.
            resolvedMovies = []
            resolvedShows = []
            shouldUpdateMovies = true
            shouldUpdateShows = true
        } else if viewsOutcome.didSucceed && (!movieSectionItems.isEmpty || !showSectionItems.isEmpty) {
            resolvedMovies = movieSectionItems.isEmpty ? self.latestMovies : Array(movieSectionItems.prefix(16))
            resolvedShows = showSectionItems.isEmpty ? self.latestShows : Array(showSectionItems.prefix(16))
            shouldUpdateMovies = !movieSectionItems.isEmpty
            shouldUpdateShows = !showSectionItems.isEmpty
        } else if viewsOutcome.didSucceed {
            async let moviesTask = fetchItemsWithStatus(
                path: "/Users/\(capturedUserId)/Items/Latest?Limit=20&IncludeItemTypes=Movie&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)",
                stamp: stamp
            )
            async let showsTask = fetchItemsWithStatus(
                path: "/Users/\(capturedUserId)/Items/Latest?Limit=20&IncludeItemTypes=Series&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)",
                stamp: stamp
            )
            let (moviesOutcome, showsOutcome) = await (moviesTask, showsTask)
            guard isCurrent(stamp), homeFetchGeneration == fetchGen, !Task.isCancelled else { return }
            fallbackMoviesSucceeded = moviesOutcome.didSucceed
            fallbackShowsSucceeded = showsOutcome.didSucceed
            resolvedMovies = moviesOutcome.didSucceed ? moviesOutcome.items.filter { !$0.isEpisode } : self.latestMovies
            resolvedShows = showsOutcome.didSucceed ? showsOutcome.items.filter { !$0.isEpisode } : self.latestShows
            shouldUpdateMovies = moviesOutcome.didSucceed
            shouldUpdateShows = showsOutcome.didSucceed
        } else {
            resolvedMovies = self.latestMovies
            resolvedShows = self.latestShows
        }

        guard isCurrent(stamp), homeFetchGeneration == fetchGen, !Task.isCancelled else { return }
        let anyEndpointSucceeded = viewsOutcome.didSucceed
            || resumeOutcome.didSucceed
            || nextUpOutcome.didSucceed
            || anyLibrarySectionSucceeded
            || fallbackMoviesSucceeded
            || fallbackShowsSucceeded
        let hasCoreHomeContent = !sections.isEmpty || !resolvedMovies.isEmpty || !resolvedShows.isEmpty
        if !hasCoreHomeContent && !viewsOutcome.didSucceed && !resumeOutcome.didSucceed && errorMessage == nil {
            errorMessage = "无法加载首页内容，请检查服务器或网络状态"
        }
        withAnimation(.easeOut(duration: 0.32)) {
            if viewsOutcome.didSucceed {
                self.libraries = orderedViews
                self.librarySections = sections
            }
            if resumeOutcome.didSucceed {
                self.resumeItems = mergedContinue.resume
            }
            if nextUpOutcome.didSucceed || resumeOutcome.didSucceed {
                self.nextUpItems = mergedContinue.nextUp
            }
            if shouldUpdateMovies {
                self.latestMovies = resolvedMovies.map { overlayLiveUserData(on: $0) }
            }
            if shouldUpdateShows {
                self.latestShows = resolvedShows.map { overlayLiveUserData(on: $0) }
            }
        }

        if anyEndpointSucceeded {
            persistCurrentHomeSnapshot(for: stamp.profileID)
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
                    guard !Task.isCancelled, self.isCurrent(stamp) else { break }
                    await self.probeItemUserDataIfNeeded(itemId: id)
                }
            }
        }
    }



    // MARK: - Internal Item Fetch Helpers

    func fetchNextUpResult(userId capturedUserId: String? = nil, stamp: SessionStamp? = nil) async -> (items: [EmbyItem], total: Int, didSucceed: Bool) {
        let uid = capturedUserId ?? self.userId
        let primaryPath = "/Shows/NextUp?UserId=\(uid)&Limit=16&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=BasicSyncInfo,Overview,PrimaryImageAspectRatio,MediaSources,MediaStreams,Genres,DateCreated"
        let primary = await fetchItemsWithDetailedStatus(path: primaryPath, stamp: stamp)
        if primary.statusCode == 400 {
            let fallbackPath = "/Shows/NextUp?UserId=\(uid)&Limit=16"
            let fallback = await fetchItemsWithDetailedStatus(path: fallbackPath, stamp: stamp)
            return (fallback.items, fallback.total, fallback.didSucceed)
        }
        return (primary.items, primary.total, primary.didSucceed)
    }

    func fetchItems(path: String, stamp: SessionStamp? = nil) async -> [EmbyItem] {
        await fetchItemsWithCount(path: path, stamp: stamp).items
    }

    func fetchItemsWithCount(path: String, stamp: SessionStamp? = nil) async -> (items: [EmbyItem], total: Int) {
        let res = await fetchItemsWithStatus(path: path, stamp: stamp)
        return (res.items, res.total)
    }

    func fetchItemsWithStatus(path: String, stamp: SessionStamp? = nil) async -> (items: [EmbyItem], total: Int, didSucceed: Bool) {
        let res = await fetchItemsWithDetailedStatus(path: path, stamp: stamp)
        return (res.items, res.total, res.didSucceed)
    }

    private func fetchItemsWithDetailedStatus(path: String, stamp: SessionStamp? = nil) async -> (items: [EmbyItem], total: Int, didSucceed: Bool, statusCode: Int?) {
        guard let effectiveStamp = stamp ?? currentStamp(),
              isCurrent(effectiveStamp),
              let url = endpointURL(path) else {
            return ([], 0, false, nil)
        }
        let capturedSession = self.session
        var req = URLRequest(url: url)
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }

        let startedAt = CFAbsoluteTimeGetCurrent()
        do {
            let (data, res) = try await capturedSession.data(for: req)
            let durMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            guard isCurrent(effectiveStamp), !Task.isCancelled else {
                return ([], 0, false, nil)
            }
            let statusCode = (res as? HTTPURLResponse)?.statusCode
            if let http = res as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                DiagnosticsLogger.shared.record(
                    category: "network",
                    route: path,
                    statusCode: http.statusCode,
                    durationMs: durMs,
                    outcome: "HTTP-\(http.statusCode)",
                    isError: true
                )
                if http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 429 {
                    self.errorMessage = describeHTTPError(statusCode: http.statusCode)
                }
                return ([], 0, false, http.statusCode)
            }
            if let wrapped = try? JSONDecoder().decode(EmbyItemsResponse.self, from: data) {
                guard isCurrent(effectiveStamp) else { return ([], 0, false, statusCode) }
                DiagnosticsLogger.shared.record(category: "network", route: path, statusCode: statusCode, durationMs: durMs, outcome: "ok")
                harvestPositiveUserData(from: wrapped.Items)
                let overlaid = wrapped.Items.map { overlayLiveUserData(on: $0) }
                return (overlaid, wrapped.TotalRecordCount ?? overlaid.count, true, statusCode)
            }
            if let array = try? JSONDecoder().decode([EmbyItem].self, from: data) {
                guard isCurrent(effectiveStamp) else { return ([], 0, false, statusCode) }
                DiagnosticsLogger.shared.record(category: "network", route: path, statusCode: statusCode, durationMs: durMs, outcome: "ok")
                harvestPositiveUserData(from: array)
                let overlaid = array.map { overlayLiveUserData(on: $0) }
                return (overlaid, overlaid.count, true, statusCode)
            }
            DiagnosticsLogger.shared.record(category: "network", route: path, statusCode: statusCode, durationMs: durMs, outcome: "decode-error", isError: true)
            return ([], 0, false, statusCode)
        } catch {
            let durMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            if !Task.isCancelled && (error as? URLError)?.code != .cancelled {
                DiagnosticsLogger.shared.record(category: "network", route: path, durationMs: durMs, outcome: "network-error", isError: true)
            }
        }
        return ([], 0, false, nil)
    }
}
