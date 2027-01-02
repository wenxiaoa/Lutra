import Foundation
import SwiftUI

// MARK: - EmbyService + Authoritative Cross-View UserData Overlay & Continue-Watching Sync

struct SeasonPlayedResult: Equatable, Sendable {
    let totalRequested: Int
    let succeededCount: Int
    let failedEpisodeIds: [String]
    let seasonEndpointSucceeded: Bool

    var isFullSuccess: Bool {
        failedEpisodeIds.isEmpty && (succeededCount > 0 || seasonEndpointSucceeded)
    }

    var isTotalFailure: Bool {
        !seasonEndpointSucceeded && succeededCount == 0
    }
}

extension EmbyService {
    func nextPlayedActionSequence(for itemId: String) -> UInt64 {
        let next = (playedActionSequence[itemId] ?? 0) &+ 1
        playedActionSequence[itemId] = next
        return next
    }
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

    func isEffectivelyPlayed(_ item: EmbyItem) -> Bool {
        if let snap = WatchedStateLedger.freshSnapshot(
            in: localPlaybackSnapshots,
            for: item.Id,
            latestConfirmedSeq: latestConfirmedPlayedSeq[item.Id] ?? 0
        ) {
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
        let hasFreshLocalSnap: Bool
        if let snap = WatchedStateLedger.freshSnapshot(
            in: localPlaybackSnapshots,
            for: item.Id,
            latestConfirmedSeq: latestConfirmedPlayedSeq[item.Id] ?? 0
        ) {
            result = result.withLocalPosition(seconds: snap.seconds, knownDurationSeconds: snap.duration)
            hasFreshLocalSnap = true
        } else {
            hasFreshLocalSnap = false
        }
        let effPlayed = isEffectivelyPlayed(result)
        let effFav = isEffectivelyFavorite(result)
        let hasResidualTicksWhilePlayed = effPlayed && !hasFreshLocalSnap && ((result.UserData?.PlaybackPositionTicks ?? 0) > 0)
        if result.UserData?.Played != effPlayed || result.UserData?.IsFavorite != effFav || hasResidualTicksWhilePlayed {
            var ud = result.UserData ?? EmbyUserData()
            ud.Played = effPlayed
            ud.IsFavorite = effFav
            if effPlayed && !hasFreshLocalSnap {
                ud.PlaybackPositionTicks = 0
                ud.PlayedPercentage = 100
            }
            result.UserData = ud
        }
        return result
    }

    func recordLocalPlaybackProgress(item: EmbyItem, seconds: Double, knownDuration: Double, stamp: SessionStamp? = nil) {
        if let stamp, !isCurrent(stamp) { return }
        guard seconds > 2, activeProfileId != nil else { return }
        let seq = nextPlayedActionSequence(for: item.Id)
        unmarkHiddenFromResume(item.Id)
        let newSnap = LocalPlaybackSnapshot(seconds: seconds, duration: knownDuration, updatedAt: Date(), actionSeq: seq)
        localPlaybackSnapshots[item.Id] = newSnap

        let updatedItem = item.withLocalPosition(seconds: seconds, knownDurationSeconds: knownDuration)
        var changedIds: Set<String> = [item.Id]
        var forcedOverrides: [String: Bool] = [:]
        if updatedItem.isPlayed {
            explicitlyUnplayedIds.remove(item.Id)
            if playedItemIds.insert(item.Id).inserted {
                persistKnownUserDataSets()
            }
            resumeItems.removeAll { $0.Id == item.Id }
        } else {
            explicitlyUnplayedIds.insert(item.Id)
            if playedItemIds.remove(item.Id) != nil {
                persistKnownUserDataSets()
            }
            let liveUpdated = overlayLiveUserData(on: updatedItem)
            resumeItems.removeAll { $0.Id == item.Id }
            resumeItems.insert(liveUpdated, at: 0)
        }
        if (inFlightPlayedCount[item.Id] ?? 0) > 0 {
            latestConfirmedPlayedSeq[item.Id] = seq
            confirmedPlayedBaseline[item.Id] = ConfirmedPlayedBaseline(
                wasPlayed: updatedItem.isPlayed,
                wasExplicitUnplayed: !updatedItem.isPlayed,
                wasVerified: true,
                snapshot: newSnap,
                removedResumeItems: []
            )
        }
        reconcileSeasonsContaining(itemId: item.Id, forcedOverrides: &forcedOverrides, changedIds: &changedIds)
        if changedIds.count > 1 {
            persistKnownUserDataSets()
        }
        propagateUserDataIntoLoadedCollections(for: changedIds, forcedPlayedOverrides: forcedOverrides)
    }

    func overlayFreshLocalProgress(on item: EmbyItem) -> EmbyItem {
        overlayLiveUserData(on: item)
    }

    func harvestPositiveUserData(from items: [EmbyItem]) {
        guard activeProfileId != nil else { return }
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
        guard activeProfileId != nil else { return }
        verifiedUserDataIds.insert(item.Id)
        var didChange = false

        let hasRecentLocalSnap = WatchedStateLedger.freshSnapshot(
            in: localPlaybackSnapshots,
            for: item.Id,
            latestConfirmedSeq: latestConfirmedPlayedSeq[item.Id] ?? 0
        ) != nil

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
        propagateUserDataIntoLoadedCollections(for: [itemId])
    }

    func propagateUserDataIntoLoadedCollections(
        for itemIds: Set<String>,
        forcedPlayedOverrides: [String: Bool] = [:],
        forcedFavoriteOverrides: [String: Bool] = [:]
    ) {
        guard !itemIds.isEmpty else { return }
        var touchedHome = false

        func applyOverlay(_ item: EmbyItem) -> EmbyItem {
            var result = item
            if let forcedPlayed = forcedPlayedOverrides[item.Id] {
                var ud = result.UserData ?? EmbyUserData()
                ud.Played = forcedPlayed
                if !forcedPlayed && ud.PlayedPercentage == 100 {
                    ud.PlayedPercentage = nil
                }
                result.UserData = ud
            }
            if let forcedFav = forcedFavoriteOverrides[item.Id] {
                var ud = result.UserData ?? EmbyUserData()
                ud.IsFavorite = forcedFav
                result.UserData = ud
            }
            return overlayLiveUserData(on: result)
        }

        for idx in resumeItems.indices where itemIds.contains(resumeItems[idx].Id) {
            resumeItems[idx] = applyOverlay(resumeItems[idx])
            touchedHome = true
        }
        for idx in nextUpItems.indices where itemIds.contains(nextUpItems[idx].Id) {
            nextUpItems[idx] = applyOverlay(nextUpItems[idx])
            touchedHome = true
        }
        for idx in latestMovies.indices where itemIds.contains(latestMovies[idx].Id) {
            latestMovies[idx] = applyOverlay(latestMovies[idx])
            touchedHome = true
        }
        for idx in latestShows.indices where itemIds.contains(latestShows[idx].Id) {
            latestShows[idx] = applyOverlay(latestShows[idx])
            touchedHome = true
        }
        for sIdx in librarySections.indices {
            var updatedItems = librarySections[sIdx].items
            var sectionModified = false
            for iIdx in updatedItems.indices where itemIds.contains(updatedItems[iIdx].Id) {
                updatedItems[iIdx] = applyOverlay(updatedItems[iIdx])
                sectionModified = true
            }
            if sectionModified {
                librarySections[sIdx].items = updatedItems
                touchedHome = true
            }
        }
        for idx in cachedFavoriteItems.indices where itemIds.contains(cachedFavoriteItems[idx].Id) {
            cachedFavoriteItems[idx] = applyOverlay(cachedFavoriteItems[idx])
        }

        if touchedHome, let pid = activeProfileId {
            persistCurrentHomeSnapshot(for: pid)
        }
    }

    func probeItemUserDataIfNeeded(itemId: String) async {
        guard isLoggedIn,
              let stamp = currentStamp(),
              !itemId.isEmpty,
              !verifiedUserDataIds.contains(itemId),
              !inFlightUserDataProbeIds.contains(itemId),
              let url = endpointURL("/Users/\(userId)/Items/\(itemId)") else {
            return
        }
        inFlightUserDataProbeIds.insert(itemId)
        defer {
            if isCurrent(stamp) {
                inFlightUserDataProbeIds.remove(itemId)
            }
        }

        let capturedSession = self.session
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, res) = try? await capturedSession.data(for: req),
              isCurrent(stamp),
              !Task.isCancelled,
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(EmbyItem.self, from: data),
              isCurrent(stamp) else {
            return
        }
        applyAuthoritativeItemUserData(decoded)
    }

    func enqueueViewportUserDataCalibration(itemId: String) {
        guard isLoggedIn,
              let stamp = currentStamp(),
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
            while let self, !Task.isCancelled, self.isLoggedIn, self.isCurrent(stamp) {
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
            if let self, self.isCurrent(stamp) {
                self.viewportProbeWorkerTask = nil
            }
        }
    }

    func syncFavoritesRegistryFromServer() async {
        guard let stamp = currentStamp() else { return }
        let result = await fetchAllFavoritesResult(
            sortBy: "DateCreated,SortName",
            sortOrder: "Descending",
            watchedFilter: nil,
            expectedStamp: stamp
        )
        _ = result
    }

    /// Shared per-rail merge helper used by both `fetchHomeContent` and `refreshContinueWatchingAfterPlayback`.
    /// Failed rails retain existing rows; succeeded empty rails clear legitimately; NextUp is always deduped against final Resume.
    func mergeContinueWatchingRails(
        resumeOutcome: (items: [EmbyItem], total: Int, didSucceed: Bool),
        nextUpOutcome: (items: [EmbyItem], total: Int, didSucceed: Bool)
    ) -> (resume: [EmbyItem], nextUp: [EmbyItem]) {
        let hiddenIds = loadHiddenResumeIds()
        let nextResumeItems: [EmbyItem]
        if resumeOutcome.didSucceed {
            nextResumeItems = resumeOutcome.items
                .filter { !hiddenIds.contains($0.Id) }
                .map { overlayLiveUserData(on: $0) }
        } else {
            nextResumeItems = self.resumeItems
                .filter { !hiddenIds.contains($0.Id) }
                .map { overlayLiveUserData(on: $0) }
        }
        let resumeIds = Set(nextResumeItems.map(\.Id))
        let nextUpCandidates = nextUpOutcome.didSucceed ? nextUpOutcome.items : self.nextUpItems
        let nextNextUpItems = nextUpCandidates
            .filter { !resumeIds.contains($0.Id) && !hiddenIds.contains($0.Id) }
            .map { overlayLiveUserData(on: $0) }
        return (nextResumeItems, nextNextUpItems)
    }

    func refreshContinueWatchingAfterPlayback(stamp: SessionStamp? = nil) async {
        guard isLoggedIn, let effectiveStamp = stamp ?? currentStamp(), isCurrent(effectiveStamp) else { return }
        let capturedUserId = self.userId
        async let resumeTask = fetchItemsWithStatus(
            path: "/Users/\(capturedUserId)/Items/Resume?Limit=16&Recursive=true&MediaTypes=Video&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)",
            stamp: effectiveStamp
        )
        async let nextUpTask = fetchNextUpResult(userId: capturedUserId, stamp: effectiveStamp)
        let (resumeOutcome, nextUpOutcome) = await (resumeTask, nextUpTask)
        guard isCurrent(effectiveStamp), !Task.isCancelled else { return }
        guard resumeOutcome.didSucceed || nextUpOutcome.didSucceed else { return }

        let merged = mergeContinueWatchingRails(
            resumeOutcome: resumeOutcome,
            nextUpOutcome: nextUpOutcome
        )

        withAnimation(.easeOut(duration: 0.24)) {
            if resumeOutcome.didSucceed {
                self.resumeItems = merged.resume
            }
            if nextUpOutcome.didSucceed || resumeOutcome.didSucceed {
                self.nextUpItems = merged.nextUp
            }
        }
        persistCurrentHomeSnapshot(for: effectiveStamp.profileID)
    }

    // MARK: - Favorite, Item & Whole-Season Watched State Actions

    private func beginPlayedInFlight(id: String, removingResumeWhenPlayed played: Bool) -> UInt64 {
        let removed = played ? resumeItems.filter { $0.Id == id } : []
        let removedSnap = localPlaybackSnapshots.removeValue(forKey: id)
        if (inFlightPlayedCount[id] ?? 0) == 0 {
            confirmedPlayedBaseline[id] = ConfirmedPlayedBaseline(
                wasPlayed: playedItemIds.contains(id),
                wasExplicitUnplayed: explicitlyUnplayedIds.contains(id),
                wasVerified: verifiedUserDataIds.contains(id),
                snapshot: removedSnap,
                removedResumeItems: removed
            )
        } else if !removed.isEmpty, confirmedPlayedBaseline[id]?.removedResumeItems.isEmpty ?? true {
            confirmedPlayedBaseline[id]?.removedResumeItems = removed
        }
        inFlightPlayedCount[id] = (inFlightPlayedCount[id] ?? 0) + 1
        return nextPlayedActionSequence(for: id)
    }

    private func finishPlayedInFlight<S: Sequence>(ids: S) where S.Element == String {
        for id in ids {
            let remaining = max((inFlightPlayedCount[id] ?? 1) - 1, 0)
            if remaining == 0 {
                inFlightPlayedCount.removeValue(forKey: id)
                confirmedPlayedBaseline.removeValue(forKey: id)
                latestConfirmedPlayedSeq.removeValue(forKey: id)
                latestFailedPlayedSeq.removeValue(forKey: id)
            } else {
                inFlightPlayedCount[id] = remaining
            }
        }
    }

    @discardableResult
    private func confirmPlayedBaseline(id: String, actionSeq: UInt64, played: Bool) -> Bool {
        if actionSeq > (latestConfirmedPlayedSeq[id] ?? 0) {
            latestConfirmedPlayedSeq[id] = actionSeq
            confirmedPlayedBaseline[id] = ConfirmedPlayedBaseline(
                wasPlayed: played,
                wasExplicitUnplayed: !played,
                wasVerified: true,
                snapshot: nil,
                removedResumeItems: []
            )
            WatchedStateLedger.pruneStaleSnapshot(&localPlaybackSnapshots, for: id, upToConfirmedSeq: actionSeq)
            return true
        }
        return false
    }

    private func applyConfirmedBaselineToLocal(
        id: String,
        restoredResumeItems: inout [EmbyItem],
        forcedOverrides: inout [String: Bool],
        changedIds: inout Set<String>
    ) {
        guard let baseline = confirmedPlayedBaseline[id] else { return }
        changedIds.insert(id)
        if baseline.wasPlayed { playedItemIds.insert(id) } else { playedItemIds.remove(id) }
        if baseline.wasExplicitUnplayed { explicitlyUnplayedIds.insert(id) } else { explicitlyUnplayedIds.remove(id) }
        if baseline.wasVerified { verifiedUserDataIds.insert(id) } else { verifiedUserDataIds.remove(id) }
        forcedOverrides[id] = baseline.wasPlayed
        if let snap = WatchedStateLedger.canRestoreBaselineSnapshot(
            baseline.snapshot,
            latestConfirmedSeq: latestConfirmedPlayedSeq[id] ?? 0
        ) {
            localPlaybackSnapshots[id] = snap
        }
        restoredResumeItems.append(contentsOf: baseline.removedResumeItems)
    }

    private func reconcileSeasonAggregate(
        seasonId: String,
        allowOwnInFlightCount: Int = 0,
        forcedOverrides: inout [String: Bool],
        changedIds: inout Set<String>
    ) {
        guard (inFlightPlayedCount[seasonId] ?? 0) <= allowOwnInFlightCount else { return }
        guard let eps = seasonEpisodeRegistry[seasonId], !eps.isEmpty else { return }
        let allCurrentlyPlayed = eps.allSatisfy { playedItemIds.contains($0) }
        if allCurrentlyPlayed {
            if !playedItemIds.contains(seasonId) || explicitlyUnplayedIds.contains(seasonId) {
                explicitlyUnplayedIds.remove(seasonId)
                playedItemIds.insert(seasonId)
                forcedOverrides[seasonId] = true
                changedIds.insert(seasonId)
            }
        } else {
            if playedItemIds.contains(seasonId) {
                playedItemIds.remove(seasonId)
                explicitlyUnplayedIds.insert(seasonId)
                forcedOverrides[seasonId] = false
                changedIds.insert(seasonId)
            }
        }
    }

    private func reconcileSeasonsContaining(
        itemId: String,
        forcedOverrides: inout [String: Bool],
        changedIds: inout Set<String>
    ) {
        guard let seasonIds = episodeToSeasonIds[itemId] else { return }
        for sid in seasonIds {
            reconcileSeasonAggregate(
                seasonId: sid,
                allowOwnInFlightCount: 0,
                forcedOverrides: &forcedOverrides,
                changedIds: &changedIds
            )
        }
    }

    func setPlayed(itemId: String, played: Bool) async -> Bool {
        guard let stamp = currentStamp(),
              let url = endpointURL("/Users/\(userId)/PlayedItems/\(itemId)") else { return false }

        let capturedSession = self.session
        let capturedHeaders = self.standardHeaders
        let removedResumeItems = played ? resumeItems.filter { $0.Id == itemId } : []
        let actionSeq = beginPlayedInFlight(id: itemId, removingResumeWhenPlayed: played)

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
        for (k, v) in capturedHeaders { req.setValue(v, forHTTPHeaderField: k) }

        let result = try? await capturedSession.data(for: req)
        guard isCurrent(stamp) else { return false }
        defer { finishPlayedInFlight(ids: [itemId]) }

        guard let (_, res) = result,
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              !Task.isCancelled else {
            latestFailedPlayedSeq[itemId] = max(latestFailedPlayedSeq[itemId] ?? 0, actionSeq)
            guard playedActionSequence[itemId] == actionSeq else { return false }
            var restoredResumeItems: [EmbyItem] = []
            var forcedOverrides: [String: Bool] = [:]
            var changedIds = Set<String>()
            applyConfirmedBaselineToLocal(
                id: itemId,
                restoredResumeItems: &restoredResumeItems,
                forcedOverrides: &forcedOverrides,
                changedIds: &changedIds
            )
            reconcileSeasonsContaining(
                itemId: itemId,
                forcedOverrides: &forcedOverrides,
                changedIds: &changedIds
            )
            if !restoredResumeItems.isEmpty {
                var existingIds = Set(resumeItems.map(\.Id))
                let toRestore = restoredResumeItems.filter { existingIds.insert($0.Id).inserted }
                if !toRestore.isEmpty {
                    resumeItems.insert(contentsOf: toRestore, at: 0)
                }
            }
            if !changedIds.isEmpty {
                persistKnownUserDataSets()
                propagateUserDataIntoLoadedCollections(for: changedIds, forcedPlayedOverrides: forcedOverrides)
            }
            return false
        }

        let didAdvanceConfirmed = confirmPlayedBaseline(id: itemId, actionSeq: actionSeq, played: played)
        let latestFailed = latestFailedPlayedSeq[itemId]
        if playedActionSequence[itemId] == actionSeq
            || (didAdvanceConfirmed && latestFailed != nil && playedActionSequence[itemId] == latestFailed) {
            var forcedOverrides: [String: Bool] = [itemId: played]
            var changedIds: Set<String> = [itemId]
            verifiedUserDataIds.insert(itemId)
            if played {
                explicitlyUnplayedIds.remove(itemId)
                playedItemIds.insert(itemId)
                resumeItems.removeAll { $0.Id == itemId }
            } else {
                playedItemIds.remove(itemId)
                explicitlyUnplayedIds.insert(itemId)
            }
            reconcileSeasonsContaining(
                itemId: itemId,
                forcedOverrides: &forcedOverrides,
                changedIds: &changedIds
            )
            persistKnownUserDataSets()
            propagateUserDataIntoLoadedCollections(for: changedIds, forcedPlayedOverrides: forcedOverrides)
        }

        if played && removedResumeItems.contains(where: \.isEpisode) {
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(stamp) else { return }
                await self.refreshContinueWatchingAfterPlayback()
            }
        }
        return true
    }

    func setSeasonPlayed(
        seasonId: String?,
        episodeIds: [String],
        played: Bool,
        expectedStamp: SessionStamp? = nil
    ) async -> Bool {
        await setSeasonPlayedResult(
            seasonId: seasonId,
            episodeIds: episodeIds,
            played: played,
            expectedStamp: expectedStamp
        ).isFullSuccess
    }

    func setSeasonPlayedResult(
        seasonId: String?,
        episodeIds: [String],
        played: Bool,
        expectedStamp: SessionStamp? = nil
    ) async -> SeasonPlayedResult {
        guard let stamp = expectedStamp ?? currentStamp(), isCurrent(stamp) else {
            return SeasonPlayedResult(totalRequested: episodeIds.count, succeededCount: 0, failedEpisodeIds: episodeIds, seasonEndpointSucceeded: false)
        }
        var allTargetIds = episodeIds
        if let seasonId, !seasonId.isEmpty {
            allTargetIds.append(seasonId)
        }
        guard !allTargetIds.isEmpty else {
            return SeasonPlayedResult(totalRequested: 0, succeededCount: 0, failedEpisodeIds: [], seasonEndpointSucceeded: false)
        }

        if let seasonId, !seasonId.isEmpty, !episodeIds.isEmpty {
            seasonEpisodeRegistry[seasonId] = episodeIds
            for epId in episodeIds {
                episodeToSeasonIds[epId, default: []].insert(seasonId)
            }
        }

        let capturedSession = self.session
        let capturedHeaders = self.standardHeaders
        let capturedBase = self.cleanBaseURL
        let capturedPrefix = self.apiPrefix
        let capturedUserId = self.userId

        let targetIdSet = Set(allTargetIds)
        var actionSeqById: [String: UInt64] = [:]
        actionSeqById.reserveCapacity(targetIdSet.count)

        for id in targetIdSet {
            let seq = beginPlayedInFlight(id: id, removingResumeWhenPlayed: played)
            actionSeqById[id] = seq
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
        propagateUserDataIntoLoadedCollections(for: targetIdSet)

        var didFinishInFlight = false
        defer {
            if !didFinishInFlight && isCurrent(stamp) {
                finishPlayedInFlight(ids: targetIdSet)
            }
        }

        var seasonEndpointSucceeded = false
        if let seasonId, !seasonId.isEmpty,
           let url = endpointURL("/Users/\(capturedUserId)/PlayedItems/\(seasonId)", baseOverride: capturedBase, prefixOverride: capturedPrefix) {
            var req = URLRequest(url: url)
            req.httpMethod = played ? "POST" : "DELETE"
            for (k, v) in capturedHeaders { req.setValue(v, forHTTPHeaderField: k) }
            let result = try? await capturedSession.data(for: req)
            guard isCurrent(stamp) else {
                didFinishInFlight = true
                return SeasonPlayedResult(totalRequested: episodeIds.count, succeededCount: 0, failedEpisodeIds: episodeIds, seasonEndpointSucceeded: false)
            }
            if let (_, res) = result,
               let http = res as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                seasonEndpointSucceeded = true
            }
        }

        var failedIds = Set<String>()
        var succeededIds = Set<String>()
        var supersededIds = Set<String>()
        var forcedPlayedOverrides: [String: Bool] = [:]
        var actuallyChangedIds = Set<String>()
        let wasCancelledAfterSeason: Bool

        if seasonEndpointSucceeded {
            wasCancelledAfterSeason = false
            for id in targetIdSet {
                guard let seq = actionSeqById[id] else { continue }
                let didAdvance = confirmPlayedBaseline(id: id, actionSeq: seq, played: played)
                if playedActionSequence[id] == seq {
                    succeededIds.insert(id)
                } else {
                    supersededIds.insert(id)
                    let latestFailed = latestFailedPlayedSeq[id]
                    if didAdvance && latestFailed != nil && playedActionSequence[id] == latestFailed {
                        verifiedUserDataIds.insert(id)
                        if played {
                            explicitlyUnplayedIds.remove(id)
                            playedItemIds.insert(id)
                            resumeItems.removeAll { $0.Id == id }
                        } else {
                            playedItemIds.remove(id)
                            explicitlyUnplayedIds.insert(id)
                        }
                        forcedPlayedOverrides[id] = played
                        actuallyChangedIds.insert(id)
                    }
                }
            }
        } else if Task.isCancelled {
            wasCancelledAfterSeason = true
            for id in targetIdSet {
                if let seq = actionSeqById[id] {
                    latestFailedPlayedSeq[id] = max(latestFailedPlayedSeq[id] ?? 0, seq)
                }
                failedIds.insert(id)
            }
        } else {
            var cancelledDuringFallback = false
            for (idx, epId) in episodeIds.enumerated() {
                guard isCurrent(stamp) else {
                    didFinishInFlight = true
                    return SeasonPlayedResult(totalRequested: episodeIds.count, succeededCount: succeededIds.count, failedEpisodeIds: episodeIds.filter { !succeededIds.contains($0) }, seasonEndpointSucceeded: false)
                }
                if Task.isCancelled {
                    cancelledDuringFallback = true
                    for remId in episodeIds[idx...] {
                        if let seq = actionSeqById[remId] {
                            latestFailedPlayedSeq[remId] = max(latestFailedPlayedSeq[remId] ?? 0, seq)
                        }
                        failedIds.insert(remId)
                    }
                    break
                }
                // Never send a stale fallback request for an episode already modified by a newer single-episode action.
                guard let seq = actionSeqById[epId], playedActionSequence[epId] == seq else {
                    supersededIds.insert(epId)
                    continue
                }
                guard let url = endpointURL("/Users/\(capturedUserId)/PlayedItems/\(epId)", baseOverride: capturedBase, prefixOverride: capturedPrefix) else {
                    latestFailedPlayedSeq[epId] = max(latestFailedPlayedSeq[epId] ?? 0, seq)
                    failedIds.insert(epId)
                    continue
                }
                var req = URLRequest(url: url)
                req.httpMethod = played ? "POST" : "DELETE"
                for (k, v) in capturedHeaders { req.setValue(v, forHTTPHeaderField: k) }
                let result = try? await capturedSession.data(for: req)
                guard isCurrent(stamp) else {
                    didFinishInFlight = true
                    return SeasonPlayedResult(totalRequested: episodeIds.count, succeededCount: succeededIds.count, failedEpisodeIds: episodeIds.filter { !succeededIds.contains($0) }, seasonEndpointSucceeded: false)
                }
                let ok: Bool = {
                    if let (_, res) = result, let http = res as? HTTPURLResponse {
                        return (200...299).contains(http.statusCode)
                    }
                    return false
                }()
                // Re-check sequence AFTER await so late fallback ACKs never overwrite newer mutations or confirm stale baselines.
                let stillCurrentSeq = (playedActionSequence[epId] == seq)
                if ok {
                    let didAdvance = confirmPlayedBaseline(id: epId, actionSeq: seq, played: played)
                    if stillCurrentSeq {
                        succeededIds.insert(epId)
                    } else {
                        supersededIds.insert(epId)
                        let latestFailed = latestFailedPlayedSeq[epId]
                        if didAdvance && latestFailed != nil && playedActionSequence[epId] == latestFailed {
                            verifiedUserDataIds.insert(epId)
                            if played {
                                explicitlyUnplayedIds.remove(epId)
                                playedItemIds.insert(epId)
                                resumeItems.removeAll { $0.Id == epId }
                            } else {
                                playedItemIds.remove(epId)
                                explicitlyUnplayedIds.insert(epId)
                            }
                            forcedPlayedOverrides[epId] = played
                            actuallyChangedIds.insert(epId)
                        }
                    }
                } else {
                    latestFailedPlayedSeq[epId] = max(latestFailedPlayedSeq[epId] ?? 0, seq)
                    if stillCurrentSeq {
                        failedIds.insert(epId)
                    } else {
                        supersededIds.insert(epId)
                    }
                }
                if Task.isCancelled {
                    cancelledDuringFallback = true
                    if idx + 1 < episodeIds.count {
                        for remId in episodeIds[(idx + 1)...] {
                            if let rSeq = actionSeqById[remId] {
                                latestFailedPlayedSeq[remId] = max(latestFailedPlayedSeq[remId] ?? 0, rSeq)
                            }
                            failedIds.insert(remId)
                        }
                    }
                    break
                }
            }
            wasCancelledAfterSeason = cancelledDuringFallback
        }

        guard isCurrent(stamp) else {
            didFinishInFlight = true
            return SeasonPlayedResult(totalRequested: episodeIds.count, succeededCount: 0, failedEpisodeIds: episodeIds, seasonEndpointSucceeded: false)
        }

        // Incremental per-episode rollback from confirmed server baseline.
        var restoredResumeItems: [EmbyItem] = []
        for id in failedIds where id != seasonId {
            guard let seq = actionSeqById[id], playedActionSequence[id] == seq else { continue }
            applyConfirmedBaselineToLocal(
                id: id,
                restoredResumeItems: &restoredResumeItems,
                forcedOverrides: &forcedPlayedOverrides,
                changedIds: &actuallyChangedIds
            )
        }

        // Reconcile the season aggregate flag against real episode states (or confirmed baseline when episodeIds is empty).
        if let seasonId, !seasonId.isEmpty {
            let seasonSeq = actionSeqById[seasonId]
            let seasonUnchanged = seasonSeq.map { playedActionSequence[seasonId] == $0 } ?? false
            if episodeIds.isEmpty {
                if !seasonEndpointSucceeded {
                    if let seasonSeq {
                        latestFailedPlayedSeq[seasonId] = max(latestFailedPlayedSeq[seasonId] ?? 0, seasonSeq)
                    }
                    failedIds.insert(seasonId)
                    if seasonUnchanged {
                        applyConfirmedBaselineToLocal(
                            id: seasonId,
                            restoredResumeItems: &restoredResumeItems,
                            forcedOverrides: &forcedPlayedOverrides,
                            changedIds: &actuallyChangedIds
                        )
                    }
                } else if seasonUnchanged {
                    succeededIds.insert(seasonId)
                }
            } else {
                if !seasonEndpointSucceeded && (!failedIds.isEmpty || wasCancelledAfterSeason) {
                    if let seasonSeq {
                        latestFailedPlayedSeq[seasonId] = max(latestFailedPlayedSeq[seasonId] ?? 0, seasonSeq)
                    }
                    failedIds.insert(seasonId)
                }
                if seasonUnchanged {
                    let allCurrentlyPlayed = episodeIds.allSatisfy { playedItemIds.contains($0) }
                    if (inFlightPlayedCount[seasonId] ?? 1) <= 1 {
                        if allCurrentlyPlayed {
                            if !playedItemIds.contains(seasonId) || explicitlyUnplayedIds.contains(seasonId) {
                                explicitlyUnplayedIds.remove(seasonId)
                                playedItemIds.insert(seasonId)
                                forcedPlayedOverrides[seasonId] = true
                                actuallyChangedIds.insert(seasonId)
                            }
                            if supersededIds.isEmpty && failedIds.isEmpty && !wasCancelledAfterSeason {
                                succeededIds.insert(seasonId)
                            } else if !supersededIds.isEmpty && failedIds.isEmpty {
                                succeededIds.insert(seasonId)
                            }
                        } else {
                            if playedItemIds.contains(seasonId) {
                                playedItemIds.remove(seasonId)
                                explicitlyUnplayedIds.insert(seasonId)
                                forcedPlayedOverrides[seasonId] = false
                                actuallyChangedIds.insert(seasonId)
                            }
                            if !supersededIds.isEmpty || !failedIds.isEmpty || wasCancelledAfterSeason {
                                failedIds.insert(seasonId)
                            }
                        }
                    }
                }
            }
        }

        if !restoredResumeItems.isEmpty {
            var existingResumeIds = Set(resumeItems.map(\.Id))
            let toInsert = restoredResumeItems.filter { existingResumeIds.insert($0.Id).inserted }
            if !toInsert.isEmpty {
                resumeItems.insert(contentsOf: toInsert, at: 0)
            }
        }
        if !actuallyChangedIds.isEmpty {
            persistKnownUserDataSets()
            propagateUserDataIntoLoadedCollections(for: actuallyChangedIds, forcedPlayedOverrides: forcedPlayedOverrides)
        }

        finishPlayedInFlight(ids: targetIdSet)
        didFinishInFlight = true

        let failedEpIds = episodeIds.filter { failedIds.contains($0) }
        let succeededEpCount = episodeIds.filter { succeededIds.contains($0) }.count
        if !succeededIds.isEmpty && !wasCancelledAfterSeason {
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(stamp) else { return }
                await self.refreshContinueWatchingAfterPlayback()
            }
        }
        return SeasonPlayedResult(
            totalRequested: episodeIds.count,
            succeededCount: succeededEpCount,
            failedEpisodeIds: failedEpIds,
            seasonEndpointSucceeded: seasonEndpointSucceeded && !wasCancelledAfterSeason
        )
    }

    private func bumpFavoriteMutationVersion(for itemId: String) {
        favoriteMutationVersion &+= 1
        favoriteItemMutationVersion[itemId] = favoriteMutationVersion
    }

    func setFavorite(itemId: String, favorite: Bool, itemSnapshot: EmbyItem? = nil) async -> Bool {
        guard let stamp = currentStamp(),
              let url = endpointURL("/Users/\(userId)/FavoriteItems/\(itemId)") else { return false }

        let capturedSession = self.session
        let capturedHeaders = self.standardHeaders

        if (inFlightFavoriteCount[itemId] ?? 0) == 0 {
            confirmedFavoriteBaseline[itemId] = (
                wasFavorite: favoriteItemIds.contains(itemId),
                wasExplicitUnfav: explicitlyUnfavoritedIds.contains(itemId),
                cachedItem: cachedFavoriteItems.first(where: { $0.Id == itemId })
            )
        }
        inFlightFavoriteCount[itemId] = (inFlightFavoriteCount[itemId] ?? 0) + 1

        let actionSeq = (favoriteActionSequence[itemId] ?? 0) &+ 1
        favoriteActionSequence[itemId] = actionSeq
        bumpFavoriteMutationVersion(for: itemId)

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
        for (k, v) in capturedHeaders { req.setValue(v, forHTTPHeaderField: k) }

        let result = try? await capturedSession.data(for: req)
        guard isCurrent(stamp) else { return false }

        let remainingCount = max((inFlightFavoriteCount[itemId] ?? 1) - 1, 0)
        inFlightFavoriteCount[itemId] = remainingCount
        defer {
            if (inFlightFavoriteCount[itemId] ?? 0) == 0 {
                inFlightFavoriteCount.removeValue(forKey: itemId)
                confirmedFavoriteBaseline.removeValue(forKey: itemId)
                latestConfirmedFavoriteSeq.removeValue(forKey: itemId)
                latestFailedFavoriteSeq.removeValue(forKey: itemId)
            }
        }

        guard let (_, res) = result,
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              !Task.isCancelled else {
            latestFailedFavoriteSeq[itemId] = max(latestFailedFavoriteSeq[itemId] ?? 0, actionSeq)
            // Roll back to the confirmed server baseline (never an unconfirmed intermediate optimistic state).
            guard favoriteActionSequence[itemId] == actionSeq,
                  let baseline = confirmedFavoriteBaseline[itemId] else { return false }
            bumpFavoriteMutationVersion(for: itemId)
            if baseline.wasFavorite {
                favoriteItemIds.insert(itemId)
                if let restored = baseline.cachedItem, !cachedFavoriteItems.contains(where: { $0.Id == itemId }) {
                    cachedFavoriteItems.insert(overlayLiveUserData(on: restored), at: 0)
                }
            } else {
                favoriteItemIds.remove(itemId)
                cachedFavoriteItems.removeAll { $0.Id == itemId }
            }
            if baseline.wasExplicitUnfav {
                explicitlyUnfavoritedIds.insert(itemId)
            } else {
                explicitlyUnfavoritedIds.remove(itemId)
            }
            persistKnownUserDataSets()
            propagateUserDataIntoLoadedCollections(for: [itemId], forcedFavoriteOverrides: [itemId: baseline.wasFavorite])
            favoritesRevision &+= 1
            return false
        }

        let confirmedCached = favorite ? (itemSnapshot ?? cachedFavoriteItems.first(where: { $0.Id == itemId })) : nil
        // Enforce monotonic confirmed sequence so a delayed earlier ACK can never overturn a newer confirmed toggle.
        let didAdvanceConfirmed = actionSeq > (latestConfirmedFavoriteSeq[itemId] ?? 0)
        if didAdvanceConfirmed {
            latestConfirmedFavoriteSeq[itemId] = actionSeq
            confirmedFavoriteBaseline[itemId] = (
                wasFavorite: favorite,
                wasExplicitUnfav: !favorite,
                cachedItem: confirmedCached
            )
        }
        bumpFavoriteMutationVersion(for: itemId)

        // If a newer toggle already failed while this newer confirmed call succeeded on the server, reconcile local state.
        let latestFailed = latestFailedFavoriteSeq[itemId]
        if favoriteActionSequence[itemId] == actionSeq
            || (didAdvanceConfirmed && latestFailed != nil && favoriteActionSequence[itemId] == latestFailed) {
            if favorite {
                explicitlyUnfavoritedIds.remove(itemId)
                favoriteItemIds.insert(itemId)
                if let confirmedCached, !cachedFavoriteItems.contains(where: { $0.Id == itemId }) {
                    cachedFavoriteItems.insert(overlayLiveUserData(on: confirmedCached), at: 0)
                }
            } else {
                favoriteItemIds.remove(itemId)
                explicitlyUnfavoritedIds.insert(itemId)
                cachedFavoriteItems.removeAll { $0.Id == itemId }
            }
            persistKnownUserDataSets()
            propagateUserDataIntoLoadedCollections(for: [itemId], forcedFavoriteOverrides: [itemId: favorite])
            favoritesRevision &+= 1
        }
        return true
    }

    func fetchAllFavorites(
        sortBy: String = "DateCreated,SortName",
        sortOrder: String = "Descending",
        watchedFilter: Bool? = nil
    ) async -> [EmbyItem] {
        await fetchAllFavoritesResult(
            sortBy: sortBy,
            sortOrder: sortOrder,
            watchedFilter: watchedFilter
        ).items
    }

    func fetchAllFavoritesResult(
        sortBy: String = "DateCreated,SortName",
        sortOrder: String = "Descending",
        watchedFilter: Bool? = nil,
        expectedStamp: SessionStamp? = nil
    ) async -> (items: [EmbyItem], didSucceed: Bool) {
        guard let stamp = expectedStamp ?? currentStamp(), isCurrent(stamp) else {
            return ([], false)
        }
        let pageSize = 300
        let maxPages = 20
        let isDefaultFullRead = (watchedFilter == nil && sortBy == "DateCreated,SortName" && sortOrder == "Descending")
        let readStartMutationVersion = favoriteMutationVersion
        let thisFullReadSeq: UInt64?
        if isDefaultFullRead {
            fullFavoritesReadSeq &+= 1
            thisFullReadSeq = fullFavoritesReadSeq
        } else {
            thisFullReadSeq = nil
        }
        let filterValue: String = {
            switch watchedFilter {
            case .some(true): return "IsFavorite,IsPlayed"
            case .some(false): return "IsFavorite,IsUnplayed"
            case .none: return "IsFavorite"
            }
        }()

        var startIndex = 0
        var pagesFetched = 0
        var serverTotal = 0
        var accumulated: [EmbyItem] = []
        var seenIds = Set<String>()
        var allSucceeded = true

        while pagesFetched < maxPages {
            var comps = URLComponents()
            comps.queryItems = [
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series,Episode,BoxSet"),
                URLQueryItem(name: "Filters", value: filterValue),
                URLQueryItem(name: "SortBy", value: sortBy),
                URLQueryItem(name: "SortOrder", value: sortOrder),
                URLQueryItem(name: "StartIndex", value: String(startIndex)),
                URLQueryItem(name: "Limit", value: String(pageSize)),
                URLQueryItem(name: "EnableImageTypes", value: "Primary,Backdrop,Thumb,Logo"),
                URLQueryItem(name: "Fields", value: standardItemFields)
            ]
            let q = comps.percentEncodedQuery ?? ""
            let outcome = await fetchItemsWithStatus(path: "/Users/\(userId)/Items?\(q)", stamp: stamp)
            guard isCurrent(stamp) else { return ([], false) }
            guard outcome.didSucceed else {
                allSucceeded = false
                break
            }
            pagesFetched += 1
            serverTotal = max(serverTotal, outcome.total)
            for item in outcome.items where seenIds.insert(item.Id).inserted {
                accumulated.append(item)
            }
            if outcome.items.isEmpty || accumulated.count >= serverTotal || outcome.items.count < pageSize {
                break
            }
            startIndex += outcome.items.count
        }

        if !allSucceeded {
            let fallback = cachedFavoriteItems
                .filter { !explicitlyUnfavoritedIds.contains($0.Id) }
                .map { overlayLiveUserData(on: $0) }
                .filter { item in
                    guard let watchedFilter else { return true }
                    return isEffectivelyPlayed(item) == watchedFilter
                }
            return (fallback, false)
        }

        // Drop stale default full reads superseded by a newer completed full read for this account.
        if let thisFullReadSeq, thisFullReadSeq < latestCompletedFullFavoritesReadSeq {
            let current = cachedFavoriteItems
                .filter { !explicitlyUnfavoritedIds.contains($0.Id) }
                .map { overlayLiveUserData(on: $0) }
            return (current, true)
        }

        // Preserve any item mutated locally (or still in flight) after this GET started.
        var protectedIds = Set<String>()
        for (id, version) in favoriteItemMutationVersion where version > readStartMutationVersion {
            protectedIds.insert(id)
        }
        for (id, count) in inFlightFavoriteCount where count > 0 {
            protectedIds.insert(id)
        }

        let serverFavIds = Set(accumulated.map(\.Id))
        var updatedFavIds: Set<String>
        if watchedFilter == nil && serverTotal <= accumulated.count {
            updatedFavIds = serverFavIds
        } else {
            updatedFavIds = favoriteItemIds.union(serverFavIds)
        }
        for pid in protectedIds {
            if favoriteItemIds.contains(pid) {
                updatedFavIds.insert(pid)
            } else {
                updatedFavIds.remove(pid)
            }
        }
        updatedFavIds.subtract(explicitlyUnfavoritedIds)
        if favoriteItemIds != updatedFavIds {
            favoriteItemIds = updatedFavIds
            persistKnownUserDataSets()
        }

        var overlaid = accumulated
            .filter { item in
                if explicitlyUnfavoritedIds.contains(item.Id) { return false }
                if protectedIds.contains(item.Id) && !favoriteItemIds.contains(item.Id) { return false }
                return true
            }
            .map { overlayLiveUserData(on: $0) }

        var overlaidIds = Set(overlaid.map(\.Id))
        for pid in protectedIds where favoriteItemIds.contains(pid) && !overlaidIds.contains(pid) {
            if let snap = cachedFavoriteItems.first(where: { $0.Id == pid }) ?? confirmedFavoriteBaseline[pid]?.cachedItem {
                let liveSnap = overlayLiveUserData(on: snap)
                if watchedFilter == nil || isEffectivelyPlayed(liveSnap) == watchedFilter {
                    overlaid.insert(liveSnap, at: 0)
                    overlaidIds.insert(pid)
                }
            }
        }

        if let thisFullReadSeq {
            latestCompletedFullFavoritesReadSeq = thisFullReadSeq
            self.cachedFavoriteItems = overlaid
        }
        if let watchedFilter {
            return (overlaid.filter { isEffectivelyPlayed($0) == watchedFilter }, true)
        }
        return (overlaid, true)
    }

    func removeFromContinueWatching(itemId: String) async {
        guard let stamp = currentStamp() else { return }
        let capturedSession = self.session
        let capturedHeaders = self.standardHeaders

        localPlaybackSnapshots.removeValue(forKey: itemId)
        markHiddenFromResume(itemId)
        withAnimation(.easeInOut(duration: 0.22)) {
            resumeItems.removeAll { $0.Id == itemId }
            nextUpItems.removeAll { $0.Id == itemId }
        }

        if let hideURL = endpointURL("/Users/\(userId)/Items/\(itemId)/HideFromResume?Hide=true") {
            var req = URLRequest(url: hideURL)
            req.httpMethod = "POST"
            for (k, v) in capturedHeaders { req.setValue(v, forHTTPHeaderField: k) }
            _ = try? await capturedSession.data(for: req)
        }
        _ = isCurrent(stamp)
    }
}
