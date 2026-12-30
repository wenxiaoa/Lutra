import Foundation

// MARK: - Cross-Platform Watched State & Local Playback Snapshot Ledger

/// Sequence-tagged local playback snapshot used to prevent pre-mutation progress
/// from resurrecting after a newer confirmed played/unplayed mutation.
struct LocalPlaybackSnapshot: Equatable, Sendable {
    var seconds: Double
    var duration: Double
    var updatedAt: Date
    var actionSeq: UInt64
}

struct ConfirmedPlayedBaseline: Equatable, Sendable {
    var wasPlayed: Bool
    var wasExplicitUnplayed: Bool
    var wasVerified: Bool
    var snapshot: LocalPlaybackSnapshot?
    var removedResumeItems: [EmbyItem]
}

enum WatchedStateLedger {
    static let defaultSnapshotTTL: TimeInterval = 25

    /// Returns a local playback snapshot only when it is both fresh and at least as new
    /// as the latest server-confirmed played/unplayed sequence for the item.
    static func freshSnapshot(
        in snapshots: [String: LocalPlaybackSnapshot],
        for itemId: String,
        latestConfirmedSeq: UInt64,
        now: Date = Date(),
        maxAge: TimeInterval = defaultSnapshotTTL
    ) -> LocalPlaybackSnapshot? {
        guard let snap = snapshots[itemId] else { return nil }
        guard now.timeIntervalSince(snap.updatedAt) <= maxAge else { return nil }
        guard snap.actionSeq >= latestConfirmedSeq else { return nil }
        return snap
    }

    /// Removes any snapshot whose action sequence is older than or equal to a confirmed server mutation.
    static func pruneStaleSnapshot(
        _ snapshots: inout [String: LocalPlaybackSnapshot],
        for itemId: String,
        upToConfirmedSeq seq: UInt64
    ) {
        guard let existing = snapshots[itemId], existing.actionSeq <= seq else { return }
        snapshots.removeValue(forKey: itemId)
    }

    /// Whether a baseline snapshot may be restored on rollback without violating a newer confirmed mutation.
    static func canRestoreBaselineSnapshot(
        _ snapshot: LocalPlaybackSnapshot?,
        latestConfirmedSeq: UInt64
    ) -> LocalPlaybackSnapshot? {
        guard let snapshot else { return nil }
        return snapshot.actionSeq >= latestConfirmedSeq ? snapshot : nil
    }
}
