import Foundation

// MARK: - Session Isolation Stamp

struct SessionStamp: Equatable, Sendable {
    let profileID: String
    let epoch: UInt64
}

// MARK: - Per-Profile Serialized Home Snapshot Store (Causal Sequence Ordering)

actor HomeSnapshotStore {
    private var latestSequence: [String: UInt64] = [:]
    private var globalCancelSequence: UInt64 = 0
    private var pendingTasks: [String: Task<Void, Never>] = [:]

    private func isStale(profileID: String, sequence: UInt64) -> Bool {
        let floor = max(latestSequence[profileID] ?? 0, globalCancelSequence)
        return sequence < floor
    }

    func scheduleWrite(
        profileID: String,
        url: URL,
        snapshot: HomeSnapshotCache,
        sequence: UInt64,
        delayNanoseconds: UInt64 = 120_000_000
    ) {
        guard !isStale(profileID: profileID, sequence: sequence) else { return }
        latestSequence[profileID] = sequence
        pendingTasks[profileID]?.cancel()

        let task = Task { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled else { return }
            guard let self else { return }
            await self.commitWriteIfCurrent(
                profileID: profileID,
                sequence: sequence,
                url: url,
                snapshot: snapshot
            )
        }
        pendingTasks[profileID] = task
    }

    func writeImmediately(
        profileID: String,
        url: URL,
        snapshot: HomeSnapshotCache,
        sequence: UInt64
    ) {
        guard !isStale(profileID: profileID, sequence: sequence) else { return }
        latestSequence[profileID] = sequence
        pendingTasks[profileID]?.cancel()
        pendingTasks[profileID] = nil

        if let encoded = try? JSONEncoder().encode(snapshot) {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? encoded.write(to: url, options: .atomic)
        }
    }

    func cancelAndDelete(profileID: String, url: URL, sequence: UInt64) {
        if sequence >= (latestSequence[profileID] ?? 0) {
            latestSequence[profileID] = sequence
        }
        pendingTasks[profileID]?.cancel()
        pendingTasks[profileID] = nil
        try? FileManager.default.removeItem(at: url)
    }

    func cancelPendingWrites(for profileID: String? = nil, sequence: UInt64) {
        if let profileID {
            if sequence >= (latestSequence[profileID] ?? 0) {
                latestSequence[profileID] = sequence
            }
            pendingTasks[profileID]?.cancel()
            pendingTasks[profileID] = nil
        } else {
            if sequence >= globalCancelSequence {
                globalCancelSequence = sequence
            }
            for pid in Set(latestSequence.keys).union(pendingTasks.keys) {
                if sequence >= (latestSequence[pid] ?? 0) {
                    latestSequence[pid] = sequence
                }
            }
            for task in pendingTasks.values {
                task.cancel()
            }
            pendingTasks.removeAll()
        }
    }

    func drainAll() async {
        let tasks = Array(pendingTasks.values)
        for task in tasks {
            await task.value
        }
    }

    private func commitWriteIfCurrent(
        profileID: String,
        sequence: UInt64,
        url: URL,
        snapshot: HomeSnapshotCache
    ) {
        guard latestSequence[profileID] == sequence, sequence >= globalCancelSequence else { return }
        if let encoded = try? JSONEncoder().encode(snapshot) {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? encoded.write(to: url, options: .atomic)
        }
        if latestSequence[profileID] == sequence {
            pendingTasks[profileID] = nil
        }
    }
}

// MARK: - Emby PlayMethod & Resolved Stream Descriptor

enum EmbyPlayMethod: String, Codable, Equatable, Sendable {
    case directPlay = "DirectPlay"
    case directStream = "DirectStream"
    case transcode = "Transcode"
}

struct ResolvedPlaybackStream {
    let url: URL
    let headers: [String: String]
    let playSessionId: String?
    let mediaSource: EmbyMediaSource?
    let allMediaSources: [EmbyMediaSource]
    let modeDescription: String // e.g. "原画直连 Direct Play"
    let playMethod: EmbyPlayMethod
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

// MARK: - Local SWR Home Snapshot Cache & Graceful Termination Flush

extension EmbyService {
    func homeSnapshotFileURL(for profileId: String) -> URL? {
        let cacheDir: URL
        if let override = snapshotDirectoryOverride {
            cacheDir = override
        } else {
            #if os(tvOS)
            guard let baseDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
                return nil
            }
            #else
            guard let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                return nil
            }
            #endif
            cacheDir = baseDir.appendingPathComponent("Lutra/HomeCache", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let safeFileName = Data(profileId.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return cacheDir.appendingPathComponent("home_\(safeFileName).json")
    }

    func loadCachedHomeSnapshot(for profileId: String) {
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

    func persistCurrentHomeSnapshot(for profileId: String, delayNanoseconds: UInt64 = 120_000_000) {
        guard activeProfileId == profileId,
              let url = homeSnapshotFileURL(for: profileId) else { return }
        let seq = nextSnapshotSequence()
        let snapshot = HomeSnapshotCache(
            libraries: libraries,
            resumeItems: resumeItems,
            nextUpItems: nextUpItems,
            latestMovies: latestMovies,
            latestShows: latestShows,
            sections: librarySections.map { CachedLibraryShelf(library: $0.library, items: $0.items) },
            savedAt: Date()
        )
        Task { [snapshotStore] in
            await snapshotStore.scheduleWrite(
                profileID: profileId,
                url: url,
                snapshot: snapshot,
                sequence: seq,
                delayNanoseconds: delayNanoseconds
            )
        }
    }

    func drainSnapshotOperationsForTesting() async {
        await snapshotStore.drainAll()
    }

    /// Pauses active playback when the app enters background (e.g. tvOS Home button / app switcher)
    /// without destroying the player session or sending Stopped, so returning to foreground resumes seamlessly.
    func handleAppBackgroundPause() async {
        guard let hook = activeSessionHook else { return }
        hook.pauseForBackground?()

        let (currentPos, knownDur) = hook.currentPositionProvider()
        let stampValid = hook.stamp.map { isCurrent($0) } ?? true
        if currentPos > 2 && stampValid {
            recordLocalPlaybackProgress(item: hook.item, seconds: currentPos, knownDuration: knownDur, stamp: hook.stamp)
            if let pid = activeProfileId, let url = homeSnapshotFileURL(for: pid) {
                let seq = nextSnapshotSequence()
                let snapshot = HomeSnapshotCache(
                    libraries: libraries,
                    resumeItems: resumeItems,
                    nextUpItems: nextUpItems,
                    latestMovies: latestMovies,
                    latestShows: latestShows,
                    sections: librarySections.map { CachedLibraryShelf(library: $0.library, items: $0.items) },
                    savedAt: Date()
                )
                await snapshotStore.writeImmediately(profileID: pid, url: url, snapshot: snapshot, sequence: seq)
            }
        }

        guard stampValid, hook.hasReportedStart() else { return }
        let pausedTicks = Int64(max(currentPos, 0) * 10_000_000)
        let itemId = hook.item.Id
        let mediaSourceId = hook.mediaSourceId
        let playSessionId = hook.playSessionId
        let playMethod = hook.playMethod
        let hookStamp = hook.stamp

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.reportPlaybackProgress(
                    itemId: itemId,
                    mediaSourceId: mediaSourceId,
                    playSessionId: playSessionId,
                    positionTicks: pausedTicks,
                    isPaused: true,
                    playMethod: playMethod,
                    stamp: hookStamp
                )
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_100_000_000)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    func flushActivePlaybackBeforeTermination() async {
        guard let hook = activeSessionHook else { return }
        activeSessionHook = nil

        let (finalPos, knownDur) = hook.currentPositionProvider()
        let stampValid = hook.stamp.map { isCurrent($0) } ?? true
        if finalPos > 2 && stampValid {
            recordLocalPlaybackProgress(item: hook.item, seconds: finalPos, knownDuration: knownDur, stamp: hook.stamp)
            if let pid = activeProfileId, let url = homeSnapshotFileURL(for: pid) {
                let seq = nextSnapshotSequence()
                let snapshot = HomeSnapshotCache(
                    libraries: libraries,
                    resumeItems: resumeItems,
                    nextUpItems: nextUpItems,
                    latestMovies: latestMovies,
                    latestShows: latestShows,
                    sections: librarySections.map { CachedLibraryShelf(library: $0.library, items: $0.items) },
                    savedAt: Date()
                )
                await snapshotStore.writeImmediately(profileID: pid, url: url, snapshot: snapshot, sequence: seq)
            }
        }

        let didStart = hook.hasReportedStart()
        hook.engineShutdown()

        guard stampValid, didStart else { return }
        let stopTicks = Int64(max(finalPos, 0) * 10_000_000)
        let itemId = hook.item.Id
        let mediaSourceId = hook.mediaSourceId
        let playSessionId = hook.playSessionId
        let hookStamp = hook.stamp

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.reportPlaybackStopped(
                    itemId: itemId,
                    mediaSourceId: mediaSourceId,
                    playSessionId: playSessionId,
                    positionTicks: stopTicks,
                    stamp: hookStamp
                )
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_100_000_000)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }
}
