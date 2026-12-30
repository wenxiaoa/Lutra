import Foundation

// MARK: - Cross-Platform Playback Session & Source-Switch Coordinator

/// Coordinates validated manual media-source switches and uncancellable `/Sessions/Playing/Stopped`
/// dispatch across macOS and tvOS without relying on UIKit or AppKit.
@MainActor
final class PlaybackSessionCoordinator {
    var sourceSwitchGate = SourceSwitchGate()
    var sourceSwitchTask: Task<Void, Never>?

    func cancelPendingSourceSwitch() {
        sourceSwitchTask?.cancel()
        sourceSwitchTask = nil
        sourceSwitchGate.invalidate()
    }

    func detachActiveSourceSwitch() {
        sourceSwitchTask = nil
        sourceSwitchGate.invalidate()
    }

    /// Resolves and strictly confirms a target media source before allowing playback transition.
    /// Returns `nil` if cancelled, superseded by a newer switch/session/account, or unconfirmed.
    func resolveValidatedSourceSwitch(
        emby: EmbyService,
        item: EmbyItem,
        targetSourceId: String,
        useUniversalEngine: Bool,
        audioStreamIndex: Int? = nil,
        subtitleStreamIndex: Int? = nil,
        currentItemIdProvider: () -> String,
        currentSessionGenerationProvider: () -> UInt64
    ) async -> (stream: ResolvedPlaybackStream?, wasSuperseded: Bool) {
        let capturedStamp = emby.currentStamp()
        let ticket = sourceSwitchGate.begin(
            itemId: item.Id,
            sessionGeneration: currentSessionGenerationProvider(),
            stamp: capturedStamp
        )
        let candidate = await emby.resolvePlaybackStream(
            for: item,
            preferredMediaSourceId: targetSourceId,
            useUniversalEngine: useUniversalEngine,
            audioStreamIndex: audioStreamIndex,
            subtitleStreamIndex: subtitleStreamIndex,
            requireConfirmedSource: true
        )
        guard !Task.isCancelled,
              sourceSwitchGate.isValid(
                ticket,
                currentItemId: currentItemIdProvider(),
                currentSessionGeneration: currentSessionGenerationProvider(),
                currentStamp: emby.currentStamp()
              ) else {
            return (nil, true)
        }
        guard let candidate, candidate.mediaSource?.Id == targetSourceId else {
            return (nil, false)
        }
        return (candidate, false)
    }

    /// Dispatches `/Sessions/Playing/Stopped` inside an independent task so cancelling an outer
    /// switch or teardown task cannot drop the stop report.
    @discardableResult
    static func dispatchUncancellableStop(
        emby: EmbyService,
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        stamp: SessionStamp?,
        refreshContinueWatching: Bool = false
    ) async -> Bool {
        let sent = await Task { @MainActor in
            let ok = await emby.reportPlaybackStopped(
                itemId: itemId,
                mediaSourceId: mediaSourceId,
                playSessionId: playSessionId,
                positionTicks: positionTicks,
                stamp: stamp
            )
            if refreshContinueWatching {
                await emby.refreshContinueWatchingAfterPlayback(stamp: stamp)
            }
            return ok
        }.value
        if !sent {
            DiagnosticsLogger.shared.record(
                category: "playback",
                route: "/Sessions/Playing/Stopped",
                outcome: "switch-stop-failed",
                isError: true
            )
        }
        return sent
    }
}
