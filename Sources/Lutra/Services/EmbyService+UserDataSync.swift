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
        let favArr = defaults.stringArray(forKey: Self.favoriteIdsStorageKey(for: profileId)) ?? []
        let playedArr = defaults.stringArray(forKey: Self.playedIdsStorageKey(for: profileId)) ?? []
        self.favoriteItemIds = Set(favArr)
        self.playedItemIds = Set(playedArr)
    }

    func persistKnownUserDataSets() {
        guard let pid = activeProfileId, !pid.isEmpty else { return }
        defaults.set(Array(favoriteItemIds), forKey: Self.favoriteIdsStorageKey(for: pid))
        defaults.set(Array(playedItemIds), forKey: Self.playedIdsStorageKey(for: pid))
    }

    func deleteKnownUserDataSets(for profileId: String) {
        defaults.removeObject(forKey: Self.favoriteIdsStorageKey(for: profileId))
        defaults.removeObject(forKey: Self.playedIdsStorageKey(for: profileId))
    }

    private func nextMutationSequence(for itemId: String) -> UInt64 {
        let next = (itemUserDataMutationSeq[itemId] ?? 0) &+ 1
        itemUserDataMutationSeq[itemId] = next
        return next
    }

    private func hasActiveLocalSnapshot(for itemId: String) -> Bool {
        guard let snap = localPlaybackSnapshots[itemId] else { return false }
        // Keep unconfirmed local playback positions intact until the server confirms sync!
        if !snap.serverConfirmed { return true }
        return Date().timeIntervalSince(snap.updatedAt) <= 25
    }

    func isEffectivelyPlayed(_ item: EmbyItem) -> Bool {
        if let snap = localPlaybackSnapshots[item.Id], hasActiveLocalSnapshot(for: item.Id) {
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
        if let snap = localPlaybackSnapshots[item.Id], hasActiveLocalSnapshot(for: item.Id) {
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

    func recordLocalPlaybackProgress(
        item: EmbyItem,
        seconds: Double,
        knownDuration: Double,
        serverConfirmed: Bool = false
    ) {
        guard seconds.isFinite && seconds > 2 else { return }
        unmarkHiddenFromResume(item.Id)
        _ = nextMutationSequence(for: item.Id)
        localPlaybackSnapshots[item.Id] = LocalPlaybackSnapshot(
            seconds: seconds,
            duration: knownDuration,
            updatedAt: Date(),
            serverConfirmed: serverConfirmed
        )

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

    func markLocalSnapshotConfirmed(for itemId: String, stamp: SessionStamp?) {
        guard isCurrentSession(stamp), var snap = localPlaybackSnapshots[itemId] else { return }
        snap.serverConfirmed = true
        snap.updatedAt = Date()
        localPlaybackSnapshots[itemId] = snap
    }

    func overlayFreshLocalProgress(on item: EmbyItem) -> EmbyItem {
        overlayLiveUserData(on: item)
    }

    func harvestPositiveUserData(from items: [EmbyItem], stamp: SessionStamp? = nil) {
        if let stamp, !isCurrentSession(stamp) { return }
        var didChange = false
        for item in items {
            if item.UserData?.IsFavorite == true && !explicitlyUnfavoritedIds.contains(item.Id) {
                if favoriteItemIds.insert(item.Id).inserted {
                    didChange = true
                }
            }
            if item.UserData?.Played == true && !explicitlyUnplayedIds.contains(item.Id) && !hasActiveLocalSnapshot(for: item.Id) {
                if playedItemIds.insert(item.Id).inserted {
                    didChange = true
                }
            }
        }
        if didChange {
            persistKnownUserDataSets()
        }
    }

    func applyAuthoritativeItemUserData(_ item: EmbyItem, stamp: SessionStamp? = nil) {
        if let stamp, !isCurrentSession(stamp) { return }
        verifiedUserDataIds.insert(item.Id)
        var didChange = false

        if !hasActiveLocalSnapshot(for: item.Id) {
            if item.UserData?.Played == true {
                explicitlyUnplayedIds.remove(item.Id)
                if playedItemIds.insert(item.Id).inserted { didChange = true }
            } else if !explicitlyUnplayedIds.contains(item.Id) || itemUserDataMutationSeq[item.Id] == nil {
                explicitlyUnplayedIds.insert(item.Id)
                if playedItemIds.remove(item.Id) != nil { didChange = true }
            }
        }

        if item.UserData?.IsFavorite == true {
            explicitlyUnfavoritedIds.remove(item.Id)
            if favoriteItemIds.insert(item.Id).inserted { didChange = true }
        } else if !explicitlyUnfavoritedIds.contains(item.Id) || itemUserDataMutationSeq[item.Id] == nil {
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

    func probeItemUserDataIfNeeded(itemId: String, stamp: SessionStamp? = nil) async {
        let effectiveStamp = stamp ?? currentSessionStamp
        guard let effectiveStamp, isCurrentSession(effectiveStamp),
              !itemId.isEmpty,
              !verifiedUserDataIds.contains(itemId),
              !inFlightUserDataProbeIds.contains(itemId),
              let url = endpointURL("/Users/\(userId)/Items/\(itemId)") else {
            return
        }
        inFlightUserDataProbeIds.insert(itemId)
        defer {
            if isCurrentSession(effectiveStamp) {
                inFlightUserDataProbeIds.remove(itemId)
            }
        }

        let seqBeforeProbe = itemUserDataMutationSeq[itemId] ?? 0
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, res) = try? await session.data(for: req),
              !Task.isCancelled,
              isCurrentSession(effectiveStamp),
              (itemUserDataMutationSeq[itemId] ?? 0) == seqBeforeProbe,
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(EmbyItem.self, from: data) else {
            return
        }
        applyAuthoritativeItemUserData(decoded, stamp: effectiveStamp)
    }

    func enqueueViewportUserDataCalibration(itemId: String) {
        guard let stamp = currentSessionStamp,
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
            defer {
                if let self, self.isCurrentSession(stamp) {
                    self.viewportProbeWorkerTask = nil
                }
            }
            while let self, !Task.isCancelled, self.isCurrentSession(stamp) {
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
                await self.probeItemUserDataIfNeeded(itemId: nextId, stamp: stamp)
                try? await Task.sleep(nanoseconds: 430_000_000)
            }
        }
    }

    func syncFavoritesRegistryFromServer(stamp: SessionStamp? = nil) async {
        let effectiveStamp = stamp ?? currentSessionStamp
        guard let effectiveStamp, isCurrentSession(effectiveStamp) else { return }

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
        let outcome = await fetchItemsWithResult(path: "/Users/\(userId)/Items?\(q)", stamp: effectiveStamp)
        guard outcome.didSucceed, isCurrentSession(effectiveStamp) else { return }

        let serverFavIds = Set(outcome.items.map(\.Id))
        let effectiveFavs = serverFavIds.subtracting(explicitlyUnfavoritedIds)
        if favoriteItemIds != effectiveFavs {
            favoriteItemIds = effectiveFavs
            persistKnownUserDataSets()
        }
        self.cachedFavoriteItems = outcome.items.map { overlayLiveUserData(on: $0) }
    }

    func refreshContinueWatchingAfterPlayback() async {
        guard let stamp = currentSessionStamp else { return }
        async let resumeTask = fetchItemsWithResult(
            path: "/Users/\(userId)/Items/Resume?Limit=16&Recursive=true&MediaTypes=Video&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)",
            stamp: stamp
        )
        async let nextUpTask = fetchNextUpResult(stamp: stamp)
        let (resumeOutcome, nextUpOutcome) = await (resumeTask, nextUpTask)
        guard isCurrentSession(stamp) else { return }

        let hiddenIds = loadHiddenResumeIds()
        if resumeOutcome.didSucceed {
            let filteredResume = resumeOutcome.items
                .filter { !hiddenIds.contains($0.Id) }
                .map { overlayLiveUserData(on: $0) }
            withAnimation(.easeOut(duration: 0.24)) {
                self.resumeItems = filteredResume
            }
        }
        if nextUpOutcome.didSucceed {
            let resumeIds = Set(self.resumeItems.map(\.Id))
            let filteredNextUp = nextUpOutcome.items
                .filter { !resumeIds.contains($0.Id) && !hiddenIds.contains($0.Id) }
                .map { overlayLiveUserData(on: $0) }
            withAnimation(.easeOut(duration: 0.24)) {
                self.nextUpItems = filteredNextUp
            }
        }
        if resumeOutcome.didSucceed || nextUpOutcome.didSucceed {
            persistCurrentHomeSnapshot(for: stamp.profileId)
        }
    }

    // MARK: - Favorite, Item & Whole-Season Watched State Actions (Race-Safe Sequence Guards!)

    func setPlayed(itemId: String, played: Bool) async -> Bool {
        guard let stamp = currentSessionStamp,
              let url = endpointURL("/Users/\(userId)/PlayedItems/\(itemId)") else { return false }

        let mutationSeq = nextMutationSequence(for: itemId)
        let previousSnap = localPlaybackSnapshots.removeValue(forKey: itemId)
        let wasInPlayed = playedItemIds.contains(itemId)
        let wasExplicitUnplayed = explicitlyUnplayedIds.contains(itemId)
        let removedResumeItems = played ? resumeItems.filter { $0.Id == itemId } : []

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

        let succeeded: Bool
        var playedStatus: Int?
        let playedStartedAt = CFAbsoluteTimeGetCurrent()
        if let (_, res) = try? await session.data(for: req),
           let http = res as? HTTPURLResponse {
            playedStatus = http.statusCode
            succeeded = (200...299).contains(http.statusCode)
        } else {
            succeeded = false
        }
        if !succeeded {
            let durMs = Int((CFAbsoluteTimeGetCurrent() - playedStartedAt) * 1000)
            DiagnosticsLogger.shared.record(
                category: "network",
                route: "/Users/{id}/PlayedItems/{id}",
                statusCode: playedStatus,
                durationMs: durMs,
                outcome: playedStatus.map { "HTTP-\($0)" } ?? "network-error",
                isError: true
            )
        }

        // Ignore late response if account switched!
        guard isCurrentSession(stamp) else { return false }

        if !succeeded {
            // Only roll back if this failed mutation is STILL the latest user intent for `itemId`!
            if itemUserDataMutationSeq[itemId] == mutationSeq {
                if let previousSnap { localPlaybackSnapshots[itemId] = previousSnap }
                if wasInPlayed { playedItemIds.insert(itemId) } else { playedItemIds.remove(itemId) }
                if wasExplicitUnplayed { explicitlyUnplayedIds.insert(itemId) } else { explicitlyUnplayedIds.remove(itemId) }
                if !removedResumeItems.isEmpty {
                    resumeItems.insert(contentsOf: removedResumeItems, at: 0)
                }
                persistKnownUserDataSets()
                propagateUserDataIntoLoadedCollections(for: itemId)
            }
            return false
        }

        if played && removedResumeItems.contains(where: \.isEpisode) {
            Task { @MainActor [weak self] in
                await self?.refreshContinueWatchingAfterPlayback()
            }
        }
        return true
    }

    /// Marks an entire TV season watched/unwatched, reporting exact succeeded & failed episode IDs
    /// and rolling back ONLY failed items whose sequence still matches the user's intent.
    func setSeasonPlayed(
        seasonId: String?,
        episodeIds: [String],
        played: Bool,
        expectedStamp: SessionStamp? = nil
    ) async -> SeasonPlayedResult {
        let stamp = expectedStamp ?? currentSessionStamp
        guard let stamp, isCurrentSession(stamp) else {
            return SeasonPlayedResult(succeededIds: [], failedIds: episodeIds)
        }

        var allTargetIds = episodeIds
        if let seasonId, !seasonId.isEmpty {
            allTargetIds.append(seasonId)
        }
        guard !allTargetIds.isEmpty else {
            return SeasonPlayedResult(succeededIds: [], failedIds: [])
        }

        struct PriorState {
            let seq: UInt64
            let snap: LocalPlaybackSnapshot?
            let wasPlayed: Bool
            let wasExplicitUnplayed: Bool
        }
        var prior: [String: PriorState] = [:]
        let targetIdSet = Set(allTargetIds)
        for id in targetIdSet {
            prior[id] = PriorState(
                seq: nextMutationSequence(for: id),
                snap: localPlaybackSnapshots.removeValue(forKey: id),
                wasPlayed: playedItemIds.contains(id),
                wasExplicitUnplayed: explicitlyUnplayedIds.contains(id)
            )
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

        var succeededIds: [String] = []
        var failedIds: [String] = []

        var seasonEndpointOK = false
        if let seasonId, !seasonId.isEmpty, let url = endpointURL("/Users/\(userId)/PlayedItems/\(seasonId)") {
            var req = URLRequest(url: url)
            req.httpMethod = played ? "POST" : "DELETE"
            for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
            if let (_, res) = try? await session.data(for: req),
               let http = res as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                seasonEndpointOK = true
            }
        }

        guard isCurrentSession(stamp) else {
            return SeasonPlayedResult(succeededIds: [], failedIds: episodeIds)
        }

        if seasonEndpointOK {
            succeededIds = episodeIds
        } else {
            for epId in episodeIds {
                guard isCurrentSession(stamp) else {
                    failedIds.append(epId)
                    continue
                }
                guard let url = endpointURL("/Users/\(userId)/PlayedItems/\(epId)") else {
                    failedIds.append(epId)
                    continue
                }
                var req = URLRequest(url: url)
                req.httpMethod = played ? "POST" : "DELETE"
                for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
                if let (_, res) = try? await session.data(for: req),
                   let http = res as? HTTPURLResponse,
                   (200...299).contains(http.statusCode) {
                    succeededIds.append(epId)
                } else {
                    failedIds.append(epId)
                }
            }
        }

        guard isCurrentSession(stamp) else {
            return SeasonPlayedResult(succeededIds: [], failedIds: episodeIds)
        }

        if !failedIds.isEmpty {
            var rollbackIds = failedIds
            if !seasonEndpointOK, let seasonId, !seasonId.isEmpty {
                rollbackIds.append(seasonId)
            }
            for id in rollbackIds {
                guard let old = prior[id], itemUserDataMutationSeq[id] == old.seq else { continue }
                if let snap = old.snap { localPlaybackSnapshots[id] = snap }
                if old.wasPlayed { playedItemIds.insert(id) } else { playedItemIds.remove(id) }
                if old.wasExplicitUnplayed { explicitlyUnplayedIds.insert(id) } else { explicitlyUnplayedIds.remove(id) }
                propagateUserDataIntoLoadedCollections(for: id)
            }
            persistKnownUserDataSets()
        }

        Task { @MainActor [weak self] in
            await self?.refreshContinueWatchingAfterPlayback()
        }
        return SeasonPlayedResult(succeededIds: succeededIds, failedIds: failedIds)
    }

    func setFavorite(itemId: String, favorite: Bool, itemSnapshot: EmbyItem? = nil) async -> Bool {
        guard let stamp = currentSessionStamp,
              let url = endpointURL("/Users/\(userId)/FavoriteItems/\(itemId)") else { return false }

        let mutationSeq = nextMutationSequence(for: itemId)
        let wasInFav = favoriteItemIds.contains(itemId)
        let wasExplicitUnfav = explicitlyUnfavoritedIds.contains(itemId)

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

        let succeeded: Bool
        var favStatus: Int?
        let favStartedAt = CFAbsoluteTimeGetCurrent()
        if let (_, res) = try? await session.data(for: req),
           let http = res as? HTTPURLResponse {
            favStatus = http.statusCode
            succeeded = (200...299).contains(http.statusCode)
        } else {
            succeeded = false
        }
        if !succeeded {
            let durMs = Int((CFAbsoluteTimeGetCurrent() - favStartedAt) * 1000)
            DiagnosticsLogger.shared.record(
                category: "network",
                route: "/Users/{id}/FavoriteItems/{id}",
                statusCode: favStatus,
                durationMs: durMs,
                outcome: favStatus.map { "HTTP-\($0)" } ?? "network-error",
                isError: true
            )
        }

        guard isCurrentSession(stamp) else { return false }

        if !succeeded {
            if itemUserDataMutationSeq[itemId] == mutationSeq {
                if wasInFav { favoriteItemIds.insert(itemId) } else { favoriteItemIds.remove(itemId) }
                if wasExplicitUnfav { explicitlyUnfavoritedIds.insert(itemId) } else { explicitlyUnfavoritedIds.remove(itemId) }
                if wasInFav, let snap = itemSnapshot, !cachedFavoriteItems.contains(where: { $0.Id == itemId }) {
                    cachedFavoriteItems.insert(overlayLiveUserData(on: snap), at: 0)
                } else if !wasInFav {
                    cachedFavoriteItems.removeAll { $0.Id == itemId }
                }
                persistKnownUserDataSets()
                propagateUserDataIntoLoadedCollections(for: itemId)
                favoritesRevision &+= 1
            }
            return false
        }
        return true
    }

    func fetchAllFavoritesResult(
        sortBy: String = "DateCreated,SortName",
        sortOrder: String = "Descending",
        watchedFilter: Bool? = nil,
        stamp: SessionStamp? = nil
    ) async -> (items: [EmbyItem], failure: NetworkFailure?) {
        let effectiveStamp = stamp ?? currentSessionStamp
        guard let effectiveStamp, isCurrentSession(effectiveStamp) else {
            return ([], NetworkFailure(kind: .cancelled, userMessage: "", diagnosticCode: "STALE"))
        }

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
        let outcome = await fetchItemsWithResult(path: "/Users/\(userId)/Items?\(q)", stamp: effectiveStamp)
        guard isCurrentSession(effectiveStamp) else {
            return ([], NetworkFailure(kind: .cancelled, userMessage: "", diagnosticCode: "STALE"))
        }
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
        if outcome.didSucceed && sortBy == "DateCreated,SortName" && sortOrder == "Descending" {
            self.cachedFavoriteItems = overlaid
        }
        if let watchedFilter {
            return (overlaid.filter { isEffectivelyPlayed($0) == watchedFilter }, outcome.failure)
        }
        return (overlaid, outcome.failure)
    }

    func fetchAllFavorites(
        sortBy: String = "DateCreated,SortName",
        sortOrder: String = "Descending",
        watchedFilter: Bool? = nil
    ) async -> [EmbyItem] {
        await fetchAllFavoritesResult(sortBy: sortBy, sortOrder: sortOrder, watchedFilter: watchedFilter).items
    }

    func removeFromContinueWatching(itemId: String) async {
        guard let stamp = currentSessionStamp else { return }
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
            guard isCurrentSession(stamp) else { return }
            _ = try? await session.data(for: req)
        }
    }
}
