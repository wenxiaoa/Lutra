import Foundation

// MARK: - Immutable Account Session Identity, Mutation Sequencing & Playback Lifecycle State Machine

/// Captured at the origin of every user action or async request so stale tasks after
/// account switch (`A -> B -> A`) or logout can never read/write the wrong account.
struct SessionStamp: Equatable, Hashable, Sendable {
    let profileId: String
    let epoch: UInt64
}

/// Identifies a single optimistic mutation on an item within a specific account session.
struct ItemMutationToken: Equatable, Sendable {
    let stamp: SessionStamp
    let itemId: String
    let sequence: UInt64
}

/// Reports exact per-episode outcome for bulk season watched/unwatched operations.
struct SeasonPlayedResult: Equatable, Sendable {
    let succeededIds: [String]
    let failedIds: [String]

    var isFullSuccess: Bool { !succeededIds.isEmpty && failedIds.isEmpty }
    var isPartialSuccess: Bool { !succeededIds.isEmpty && !failedIds.isEmpty }
    var isTotalFailure: Bool { succeededIds.isEmpty }
}

/// Reflects the actual playback delivery method sent to Emby session telemetry and HUD badges.
enum EmbyPlayMethod: String, Codable, Sendable {
    case directPlay = "DirectPlay"
    case directStream = "DirectStream"
    case transcode = "Transcode"

    var badgeLabel: String {
        switch self {
        case .directPlay: return "Direct Play"
        case .directStream: return "Direct Stream"
        case .transcode: return "HLS Transcode"
        }
    }

    var displayDescription: String {
        switch self {
        case .directPlay: return "原画直连 Direct Play"
        case .directStream: return "原画流化 Direct Stream"
        case .transcode: return "智能流化 HLS"
        }
    }
}

/// Deterministic lifecycle guard ensuring at-most-once `/Sessions/Playing/Stopped` reporting
/// and rejecting stale progress ticks, reconnects, or pre-resolution after exit/switch.
struct PlayerSessionLifecycle: Sendable {
    enum StartState: Equatable, Sendable {
        case idle
        case pending
        case sent
        case confirmed
        case stopped
    }

    private(set) var generation: UInt64
    private(set) var stamp: SessionStamp?
    private(set) var itemId: String?
    private(set) var mediaSourceId: String?
    private(set) var playSessionId: String?
    private(set) var startState: StartState = .idle
    private(set) var didConsumeStop: Bool = false

    struct StopPayload: Equatable, Sendable {
        let generation: UInt64
        let stamp: SessionStamp?
        let itemId: String
        let mediaSourceId: String?
        let playSessionId: String?
        let shouldReportStop: Bool
    }

    init(generation: UInt64 = 0) {
        self.generation = generation
    }

    @discardableResult
    mutating func beginSession(
        stamp: SessionStamp?,
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?
    ) -> UInt64 {
        generation &+= 1
        self.stamp = stamp
        self.itemId = itemId
        self.mediaSourceId = mediaSourceId
        self.playSessionId = playSessionId
        self.startState = .idle
        self.didConsumeStop = false
        return generation
    }

    func isCurrent(generation candidateGen: UInt64, stamp candidateStamp: SessionStamp?) -> Bool {
        candidateGen == generation && candidateStamp == stamp && !didConsumeStop
    }

    mutating func markStartPending(for candidateGen: UInt64) -> Bool {
        guard candidateGen == generation, startState == .idle, !didConsumeStop else { return false }
        startState = .pending
        return true
    }

    mutating func markStartSent(for candidateGen: UInt64) {
        guard candidateGen == generation, startState == .pending || startState == .idle else { return }
        startState = .sent
    }

    mutating func markStartConfirmed(for candidateGen: UInt64) {
        guard candidateGen == generation, startState == .sent || startState == .pending else { return }
        startState = .confirmed
    }

    var canSendProgress: Bool {
        !didConsumeStop && (startState == .sent || startState == .confirmed)
    }

    /// Consumes the logical stop intent exactly once. Calling again from `onDisappear`, `EOF`,
    /// back button, or `Cmd+Q` returns `nil` so duplicate `/Stopped` calls never occur.
    mutating func consumeStopIntent(for candidateGen: UInt64? = nil) -> StopPayload? {
        if let candidateGen, candidateGen != generation { return nil }
        guard !didConsumeStop, let itemId else { return nil }
        didConsumeStop = true
        let hadStarted = (startState == .pending || startState == .sent || startState == .confirmed)
        startState = .stopped
        return StopPayload(
            generation: generation,
            stamp: stamp,
            itemId: itemId,
            mediaSourceId: mediaSourceId,
            playSessionId: playSessionId,
            shouldReportStop: hadStarted
        )
    }
}
