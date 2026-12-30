import Foundation

/// Pure state machine for tvOS remote scrub preview so cancel/commit transitions
/// are deterministic and directly unit-testable.
struct ScrubPreviewState: Equatable, Sendable {
    private(set) var baseTime: Double?
    private(set) var previewTime: Double?

    var isActive: Bool {
        previewTime != nil
    }

    mutating func begin(at currentTime: Double) {
        let clamped = currentTime.isFinite && currentTime >= 0 ? currentTime : 0
        baseTime = clamped
        previewTime = clamped
    }

    mutating func update(deltaSeconds: Double, duration: Double) {
        guard let base = baseTime else { return }
        let upperBound = duration.isFinite && duration > 0 ? duration : Double.greatestFiniteMagnitude
        let raw = base + deltaSeconds
        previewTime = min(max(raw, 0), upperBound)
    }

    mutating func setPreviewTime(_ time: Double, duration: Double) {
        let upperBound = duration.isFinite && duration > 0 ? duration : Double.greatestFiniteMagnitude
        let clamped = time.isFinite ? min(max(time, 0), upperBound) : 0
        if baseTime == nil {
            baseTime = clamped
        }
        previewTime = clamped
    }

    /// Cancels an active scrub preview and returns the original base time to keep playback at.
    @discardableResult
    mutating func cancel() -> Double? {
        guard previewTime != nil else { return nil }
        let original = baseTime
        baseTime = nil
        previewTime = nil
        return original
    }

    /// Commits an active scrub preview and returns the target seek time.
    @discardableResult
    mutating func commit() -> Double? {
        guard let target = previewTime else { return nil }
        baseTime = nil
        previewTime = nil
        return target
    }
}

struct PreResolvedStreamCacheKey: Equatable, Sendable {
    let itemId: String
    let mediaSourceId: String?
    let stamp: SessionStamp?
    let useUniversalEngine: Bool
}

enum MediaVersionSwitchResolution: Equatable, Sendable {
    case matched(EmbyMediaSource)
    case keepCurrentFallback
}

struct MediaVersionSwitchPositionResult: Equatable, Sendable {
    let targetSeconds: Double
    let wasAdjustedForDurationMismatch: Bool
    let noticeMessage: String?
}

enum CrossSeasonResolver {
    static func nextRegularSeason(after currentSeasonNumber: Int, in seasons: [EmbyItem]) -> EmbyItem? {
        let floorSeason = max(currentSeasonNumber, 0)
        return seasons
            .filter { ($0.IndexNumber ?? 0) > floorSeason }
            .sorted { ($0.IndexNumber ?? 0) < ($1.IndexNumber ?? 0) }
            .first
    }
}

enum MediaVersionSwitchPolicy {
    static func resolve(
        requestedSourceId: String?,
        in sources: [EmbyMediaSource]
    ) -> MediaVersionSwitchResolution {
        guard let requestedSourceId, !requestedSourceId.isEmpty else {
            return .keepCurrentFallback
        }
        if let match = sources.first(where: { $0.Id == requestedSourceId }) {
            return .matched(match)
        }
        return .keepCurrentFallback
    }

    static func resolvePosition(
        currentSeconds: Double,
        oldDuration: Double,
        newDuration: Double
    ) -> MediaVersionSwitchPositionResult {
        guard currentSeconds.isFinite, currentSeconds > 3 else {
            return MediaVersionSwitchPositionResult(targetSeconds: 0, wasAdjustedForDurationMismatch: false, noticeMessage: nil)
        }
        guard newDuration.isFinite, newDuration > 1 else {
            return MediaVersionSwitchPositionResult(targetSeconds: currentSeconds, wasAdjustedForDurationMismatch: false, noticeMessage: nil)
        }
        let hasSignificantMismatch = oldDuration.isFinite
            && oldDuration > 60
            && newDuration > 60
            && abs(newDuration - oldDuration) > max(30.0, oldDuration * 0.05)
        if hasSignificantMismatch {
            if currentSeconds >= newDuration - 5 {
                let clamped = newDuration > 15 ? max(newDuration - 10, 0) : 0
                return MediaVersionSwitchPositionResult(
                    targetSeconds: clamped,
                    wasAdjustedForDurationMismatch: true,
                    noticeMessage: "新版本时长较短，已自动调整播放进度"
                )
            }
            return MediaVersionSwitchPositionResult(
                targetSeconds: currentSeconds,
                wasAdjustedForDurationMismatch: true,
                noticeMessage: "所选版本与原片源时长差异较大，进度可能存在偏移"
            )
        }
        if currentSeconds >= newDuration - 5 {
            return MediaVersionSwitchPositionResult(
                targetSeconds: max(newDuration - 5, 0),
                wasAdjustedForDurationMismatch: true,
                noticeMessage: nil
            )
        }
        return MediaVersionSwitchPositionResult(
            targetSeconds: currentSeconds,
            wasAdjustedForDurationMismatch: false,
            noticeMessage: nil
        )
    }
}

struct SourceSwitchTicket: Equatable {
    let generation: UInt64
    let itemId: String
    let sessionGeneration: UInt64
    let stamp: SessionStamp?
}

struct SourceSwitchGate {
    private(set) var generation: UInt64 = 0

    mutating func begin(itemId: String, sessionGeneration: UInt64, stamp: SessionStamp?) -> SourceSwitchTicket {
        generation &+= 1
        return SourceSwitchTicket(
            generation: generation,
            itemId: itemId,
            sessionGeneration: sessionGeneration,
            stamp: stamp
        )
    }

    mutating func invalidate() {
        generation &+= 1
    }

    func isValid(
        _ ticket: SourceSwitchTicket,
        currentItemId: String,
        currentSessionGeneration: UInt64,
        currentStamp: SessionStamp?
    ) -> Bool {
        ticket.generation == generation
            && ticket.itemId == currentItemId
            && ticket.sessionGeneration == currentSessionGeneration
            && ticket.stamp == currentStamp
    }
}

/// Coordinates playback session generations, idempotent teardown, session-stamp binding,
/// smart season/queue selection, and engine-switch handoff across macOS and tvOS.
@MainActor
final class PlayerSessionLifecycle {
    nonisolated static let defaultSeekStepSeconds: Double = 10

    nonisolated static func shouldDispatchReconnectStop(
        previousPlaySessionId: String?,
        newPlaySessionId: String?
    ) -> Bool {
        guard let prev = previousPlaySessionId, !prev.isEmpty,
              let next = newPlaySessionId, !next.isEmpty else {
            return true
        }
        return prev != next
    }

    private(set) var sessionGeneration: UInt64 = 0
    private(set) var didTeardownSession: Bool = false
    private(set) var sessionStamp: SessionStamp?
    var hasReportedStart: Bool = false
    private(set) var startPendingOrSent: Bool = false

    /// Begins a new playback session (initial launch, episode switch, or engine switch).
    /// Always resets `didTeardownSession` so the new session can tear down cleanly on exit.
    @discardableResult
    func beginSession(stamp: SessionStamp? = nil) -> UInt64 {
        sessionGeneration &+= 1
        didTeardownSession = false
        hasReportedStart = false
        startPendingOrSent = false
        sessionStamp = stamp
        return sessionGeneration
    }

    /// Marks the start of a session transition (e.g. episode/engine switch), invalidating
    /// in-flight work for the previous generation while returning `nil` if already torn down.
    @discardableResult
    func beginTransition() -> UInt64? {
        guard !didTeardownSession else { return nil }
        sessionGeneration &+= 1
        return sessionGeneration
    }

    func markStartInFlight() {
        startPendingOrSent = true
    }

    func markStartConfirmed() {
        startPendingOrSent = true
        hasReportedStart = true
    }

    /// Consumes and returns `true` only once if a start request is in flight or succeeded.
    @discardableResult
    func consumeStopEligibility() -> Bool {
        guard hasReportedStart || startPendingOrSent else { return false }
        hasReportedStart = false
        startPendingOrSent = false
        return true
    }

    nonisolated static func canUsePreResolvedCache(
        cachedKey: PreResolvedStreamCacheKey,
        cachedAt: Date,
        now: Date = Date(),
        maxAge: TimeInterval = 90,
        targetItemId: String,
        preferredMediaSourceId: String?,
        stamp: SessionStamp?,
        useUniversalEngine: Bool
    ) -> Bool {
        guard now.timeIntervalSince(cachedAt) < maxAge else { return false }
        return cachedKey.itemId == targetItemId
            && cachedKey.mediaSourceId == preferredMediaSourceId
            && cachedKey.stamp == stamp
            && cachedKey.useUniversalEngine == useUniversalEngine
    }

    /// Returns `true` only while `generation` matches the active, non-torn-down session.
    func isCurrent(_ generation: UInt64) -> Bool {
        !didTeardownSession && generation == sessionGeneration
    }

    /// Marks the active session as torn down and invalidates any in-flight async work.
    /// Returns `true` exactly once per active session; duplicate calls (e.g. close button + onDisappear) return `false`.
    @discardableResult
    func markTeardownIfNeeded() -> Bool {
        guard !didTeardownSession else { return false }
        didTeardownSession = true
        sessionGeneration &+= 1
        return true
    }

    /// Consumes and returns `true` only once if `reportPlaybackStart` succeeded for this session.
    @discardableResult
    func consumeReportedStart() -> Bool {
        guard hasReportedStart else { return false }
        hasReportedStart = false
        startPendingOrSent = false
        return true
    }

    /// Computes the resume position when switching engines (e.g. MPV <-> AVPlayer) or render backends.
    /// Preserves the live playback timestamp captured BEFORE toggling engine flags.
    nonisolated static func resolvedEngineSwitchPosition(
        capturedCurrentPosition: Double,
        fallbackResumeSeconds: Double,
        startFromBeginning: Bool
    ) -> Double {
        if capturedCurrentPosition.isFinite && capturedCurrentPosition > 1.0 {
            return capturedCurrentPosition
        }
        if startFromBeginning {
            return 0
        }
        return fallbackResumeSeconds.isFinite && fallbackResumeSeconds > 0 ? fallbackResumeSeconds : 0
    }

    /// On tvOS, `AVPlayerViewController` owns system transport controls and Now Playing natively.
    /// Activating custom `NowPlayingManager` with MPV handlers would hijack Siri Remote controls.
    nonisolated static func shouldUseCustomNowPlaying(isTVOS: Bool, isNativeAVKit: Bool) -> Bool {
        if isTVOS && isNativeAVKit {
            return false
        }
        return true
    }

    /// Selects the best default season for a series detail view:
    /// 1. Explicit season ID if present in `seasons`
    /// 2. Season of an active `resumeItems` or `nextUpItems` episode for this series
    /// 3. First regular season (`(IndexNumber ?? 1) > 0`, skipping Season 0 Specials)
    /// 4. Fallback to `seasons.first` when only Specials exist.
    nonisolated static func preferredSeasonId(
        in seasons: [EmbyItem],
        seriesId: String,
        resumeItems: [EmbyItem] = [],
        nextUpItems: [EmbyItem] = [],
        explicitSeasonId: String? = nil
    ) -> String? {
        guard !seasons.isEmpty else { return nil }
        let validIds = Set(seasons.map(\.Id))

        if let explicit = explicitSeasonId, validIds.contains(explicit) {
            return explicit
        }

        for candidate in (resumeItems + nextUpItems) where candidate.isEpisode && candidate.SeriesId == seriesId {
            if let sid = candidate.SeasonId, validIds.contains(sid) {
                return sid
            }
            if let sNum = candidate.ParentIndexNumber,
               let match = seasons.first(where: { $0.IndexNumber == sNum }) {
                return match.Id
            }
        }

        if let firstRegular = seasons.first(where: { ($0.IndexNumber ?? 1) > 0 }) {
            return firstRegular.Id
        }

        return seasons.first?.Id
    }

    /// Deduplicates episodes by `Id` (protecting against Emby multi-version / duplicate listings)
    /// and sorts by `(ParentIndexNumber, IndexNumber, Name)` for deterministic queue order.
    nonisolated static func sortedDeduplicatedEpisodes(_ episodes: [EmbyItem]) -> [EmbyItem] {
        var seen = Set<String>()
        let unique = episodes.filter { seen.insert($0.Id).inserted }
        return unique.sorted { lhs, rhs in
            let lSeason = lhs.ParentIndexNumber ?? 0
            let rSeason = rhs.ParentIndexNumber ?? 0
            if lSeason != rSeason { return lSeason < rSeason }
            let lEp = lhs.IndexNumber ?? Int.max
            let rEp = rhs.IndexNumber ?? Int.max
            if lEp != rEp { return lEp < rEp }
            return lhs.Name.localizedStandardCompare(rhs.Name) == .orderedAscending
        }
    }

    /// Finds the next episode after `currentItem` in a queue, handling skipped episode numbers,
    /// Season 0 Specials (never implicitly jumping from Season 0 into a regular season),
    /// unmerged multi-version entries sharing `(ParentIndexNumber, IndexNumber)`,
    /// cross-season transitions, and series finale (`nil`).
    nonisolated static func nextEpisode(after currentItem: EmbyItem, in queue: [EmbyItem]) -> EmbyItem? {
        guard !queue.isEmpty else { return nil }

        let isEpisodeLike = currentItem.isEpisode || currentItem.ParentIndexNumber != nil || currentItem.IndexNumber != nil
        if !isEpisodeLike {
            guard let idx = queue.firstIndex(where: { $0.Id == currentItem.Id }),
                  idx + 1 < queue.count else {
                return nil
            }
            return queue[idx + 1]
        }

        let curSeason = currentItem.ParentIndexNumber ?? 0
        let curEp = currentItem.IndexNumber

        func isValidNext(_ candidate: EmbyItem) -> Bool {
            if candidate.Id == currentItem.Id { return false }
            let cSeason = candidate.ParentIndexNumber ?? 0
            // Never implicitly jump from Season 0 (Specials) into a regular season
            if curSeason == 0 && cSeason > 0 {
                return false
            }
            if cSeason != curSeason {
                return curSeason > 0 && cSeason > curSeason
            }
            // Same season: skip unmerged multi-version entries with the same episode number
            if let curEp, let cEp = candidate.IndexNumber {
                return cEp > curEp
            }
            return true
        }

        if let idx = queue.firstIndex(where: { $0.Id == currentItem.Id }) {
            guard idx + 1 < queue.count else { return nil }
            return queue[(idx + 1)...].first(where: isValidNext)
        }

        // Fallback when currentItem wasn't matched by ID (e.g. alternate version ID):
        guard curEp != nil else { return nil }
        return queue.first(where: isValidNext)
    }
}
