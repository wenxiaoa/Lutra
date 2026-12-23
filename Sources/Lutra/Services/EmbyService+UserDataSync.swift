import Foundation
import SwiftUI

// MARK: - EmbyService + Authoritative Cross-View UserData Overlay & Continue-Watching Sync

extension EmbyService {
    static func favoriteIdsStorageKey(for profileId: String) -> String {
        "emby_known_fav_ids_v1_\(profileId)"
    }

    static func playedIdsStorageKey(for profileId: String) -> String {
        "emby_known_played_ids_v1_\(profileId)"
    }

    func loadKnownUserDataSets(for profileId: String) {
        let favArr = UserDefaults.standard.stringArray(forKey: Self.favoriteIdsStorageKey(for: profileId)) ?? []
        let playedArr = UserDefaults.standard.stringArray(forKey: Self.playedIdsStorageKey(for: profileId)) ?? []
        self.favoriteItemIds = Set(favArr)
        self.playedItemIds = Set(playedArr)
    }

    func persistKnownUserDataSets() {
        guard let pid = activeProfileId, !pid.isEmpty else { return }
        UserDefaults.standard.set(Array(favoriteItemIds), forKey: Self.favoriteIdsStorageKey(for: pid))
        UserDefaults.standard.set(Array(playedItemIds), forKey: Self.playedIdsStorageKey(for: pid))
    }

    static func deleteKnownUserDataSets(for profileId: String) {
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

    func harvestPositiveUserData(from items: [EmbyItem]) {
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

    func applyAuthoritativeItemUserData(_ item: EmbyItem) {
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

    func propagateUserDataIntoLoadedCollections(for itemId: String) {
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

    /// Low-rate, single-connection viewport token-bucket queue (~2.3 req/s, max concurrency 1, auto-paused during active playback).
    /// Silently calibrates authoritative `Played / IsFavorite` state for visible cards on CDN-stripped servers before hover or instant right-click.
    func enqueueViewportUserDataCalibration(itemId: String) {
        guard isLoggedIn,
              !itemId.isEmpty,
              !verifiedUserDataIds.contains(itemId),
              !inFlightUserDataProbeIds.contains(itemId) else {
            return
        }

        pendingViewportProbeIds.removeAll { $0 == itemId }
        pendingViewportProbeIds.insert(itemId, at: 0)
        if pendingViewportProbeIds.count > 36 {
            pendingViewportProbeIds.removeLast(pendingViewportProbeIds.count - 36)
        }

        guard viewportProbeWorkerTask == nil else { return }
        viewportProbeWorkerTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.isLoggedIn {
                if self.activeSessionHook != nil {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    continue
                }
                while let front = self.pendingViewportProbeIds.first,
                      self.verifiedUserDataIds.contains(front) || self.inFlightUserDataProbeIds.contains(front) {
                    self.pendingViewportProbeIds.removeFirst()
                }
                guard !self.pendingViewportProbeIds.isEmpty else { break }
                let nextId = self.pendingViewportProbeIds.removeFirst()
                await self.probeItemUserDataIfNeeded(itemId: nextId)
                try? await Task.sleep(nanoseconds: 430_000_000)
            }
            self?.viewportProbeWorkerTask = nil
        }
    }

    func syncFavoritesRegistryFromServer() async {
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
        let requestProfileId = activeProfileId
        let outcome = await fetchItemsWithStatus(path: "/Users/\(userId)/Items?\(q)")
        guard outcome.didSucceed, activeProfileId == requestProfileId else { return }

        let serverFavIds = Set(outcome.items.map(\.Id))
        let effectiveFavs: Set<String>
        if outcome.total > outcome.items.count {
            effectiveFavs = favoriteItemIds.union(serverFavIds).subtracting(explicitlyUnfavoritedIds)
        } else {
            effectiveFavs = serverFavIds.subtracting(explicitlyUnfavoritedIds)
        }
        if favoriteItemIds != effectiveFavs {
            favoriteItemIds = effectiveFavs
            persistKnownUserDataSets()
        }
        self.cachedFavoriteItems = outcome.items.map { overlayLiveUserData(on: $0) }
    }

    /// Lightweight post-playback sync: refreshes ONLY Continue Watching (`Resume` + `NextUp`) instead of re-crawling all 12 library shelves.
    func refreshContinueWatchingAfterPlayback() async {
        guard isLoggedIn else { return }
        let requestProfileId = activeProfileId
        async let resumeTask = fetchItems(
            path: "/Users/\(userId)/Items/Resume?Limit=16&Recursive=true&MediaTypes=Video&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)"
        )
        async let nextUpTask = fetchItems(
            path: "/Shows/NextUp?UserId=\(userId)&Limit=16&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)"
        )
        let (fetchedResume, fetchedNextUp) = await (resumeTask, nextUpTask)
        guard activeProfileId == requestProfileId, !Task.isCancelled else { return }
        let hiddenIds = loadHiddenResumeIds()
        let filteredResume = fetchedResume
            .filter { !hiddenIds.contains($0.Id) }
            .map { overlayLiveUserData(on: $0) }
        let resumeIds = Set(filteredResume.map(\.Id))
        let filteredNextUp = fetchedNextUp
            .filter { !resumeIds.contains($0.Id) && !hiddenIds.contains($0.Id) }
            .map { overlayLiveUserData(on: $0) }

        withAnimation(.easeOut(duration: 0.24)) {
            self.resumeItems = filteredResume
            self.nextUpItems = filteredNextUp
        }
        if let pid = activeProfileId {
            persistCurrentHomeSnapshot(for: pid)
        }
    }

    // MARK: - Favorite, Item & Whole-Season Watched State Actions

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

        if played && removedResumeItems.contains(where: \.isEpisode) {
            Task { @MainActor [weak self] in
                await self?.refreshContinueWatchingAfterPlayback()
            }
        }
        return true
    }

    /// Marks an entire TV season watched or unwatched in one operation, optimistically updating all episode IDs
    /// and syncing `/PlayedItems/{seasonId}` (with per-episode fallback if `seasonId` is absent).
    func setSeasonPlayed(seasonId: String?, episodeIds: [String], played: Bool) async -> Bool {
        var allTargetIds = episodeIds
        if let seasonId, !seasonId.isEmpty {
            allTargetIds.append(seasonId)
        }
        guard !allTargetIds.isEmpty else { return false }

        let targetIdSet = Set(allTargetIds)
        let prevPlayed = playedItemIds
        let prevUnplayed = explicitlyUnplayedIds
        let prevVerified = verifiedUserDataIds
        let prevSnapshots = localPlaybackSnapshots
        let prevResume = resumeItems

        for id in targetIdSet {
            localPlaybackSnapshots.removeValue(forKey: id)
            verifiedUserDataIds.insert(id)
            if played {
                explicitlyUnplayedIds.remove(id)
                playedItemIds.insert(id)
            } else {
                playedItemIds.remove(id)
                explicitlyUnplayedIds.insert(id)
            }
        }
        if played {
            withAnimation(.easeInOut(duration: 0.2)) {
                resumeItems.removeAll { targetIdSet.contains($0.Id) }
            }
        }
        persistKnownUserDataSets()

        var succeeded = false
        if let seasonId, !seasonId.isEmpty, let url = endpointURL("/Users/\(userId)/PlayedItems/\(seasonId)") {
            var req = URLRequest(url: url)
            req.httpMethod = played ? "POST" : "DELETE"
            for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
            if let (_, res) = try? await session.data(for: req),
               let http = res as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                succeeded = true
            }
        }

        if !succeeded {
            var okCount = 0
            for epId in episodeIds {
                guard let url = endpointURL("/Users/\(userId)/PlayedItems/\(epId)") else { continue }
                var req = URLRequest(url: url)
                req.httpMethod = played ? "POST" : "DELETE"
                for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
                if let (_, res) = try? await session.data(for: req),
                   let http = res as? HTTPURLResponse,
                   (200...299).contains(http.statusCode) {
                    okCount += 1
                }
            }
            succeeded = !episodeIds.isEmpty && okCount == episodeIds.count
        }

        if !succeeded {
            playedItemIds = prevPlayed
            explicitlyUnplayedIds = prevUnplayed
            verifiedUserDataIds = prevVerified
            localPlaybackSnapshots = prevSnapshots
            resumeItems = prevResume
            persistKnownUserDataSets()
        }

        Task { @MainActor [weak self] in
            await self?.refreshContinueWatchingAfterPlayback()
        }
        return succeeded
    }

    func setFavorite(itemId: String, favorite: Bool, itemSnapshot: EmbyItem? = nil) async -> Bool {
        guard let url = endpointURL("/Users/\(userId)/FavoriteItems/\(itemId)") else { return false }

        let wasInFav = favoriteItemIds.contains(itemId)
        let wasExplicitUnfav = explicitlyUnfavoritedIds.contains(itemId)
        let previousCachedFavorites = cachedFavoriteItems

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
            let pageFavIds = Set(outcome.items.map(\.Id))
            let serverFavIds: Set<String> = (outcome.total > outcome.items.count
                ? favoriteItemIds.union(pageFavIds)
                : pageFavIds
            ).subtracting(explicitlyUnfavoritedIds)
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
}
