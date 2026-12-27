import AppKit
import Foundation
import MediaPlayer

// MARK: - macOS System Media Center Integration (AirPods, Physical Media Keys & Control Center Now Playing)

@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    struct Handlers {
        var onPlay: () -> Void
        var onPause: () -> Void
        var onTogglePlayPause: () -> Void
        var onSkipForward: (Double) -> Void
        var onSkipBackward: (Double) -> Void
        var onSeekTo: (Double) -> Void
        var onNextTrack: (() -> Void)?
    }

    private var handlers: Handlers?
    private var activeOwnerToken: UUID?
    private var artworkTask: Task<Void, Never>?
    private var hasRegisteredTargets = false

    private var currentTitle: String = ""
    private var currentSubtitle: String = ""
    private var currentArtwork: MPMediaItemArtwork?
    private var currentArtworkURL: URL?

    // Always track the latest playback snapshot so async artwork completion never publishes stale time/rate.
    private var latestDuration: Double = 0
    private var latestElapsed: Double = 0
    private var latestRate: Double = 1.0
    private var latestIsPlaying: Bool = false

    private init() {}

    @discardableResult
    func activate(
        title: String,
        subtitle: String?,
        artworkURL: URL?,
        duration: Double,
        elapsed: Double,
        rate: Double,
        isPlaying: Bool,
        handlers: Handlers
    ) -> UUID {
        let token = UUID()
        self.activeOwnerToken = token
        self.handlers = handlers
        self.currentTitle = title
        self.currentSubtitle = subtitle ?? ""
        self.latestDuration = duration.isFinite ? max(duration, 0) : 0
        self.latestElapsed = elapsed.isFinite ? max(elapsed, 0) : 0
        self.latestRate = rate.isFinite ? max(rate, 0.1) : 1.0
        self.latestIsPlaying = isPlaying

        registerCommandTargetsIfNeeded(hasNextTrack: handlers.onNextTrack != nil)

        if currentArtworkURL != artworkURL {
            artworkTask?.cancel()
            currentArtwork = nil
            currentArtworkURL = artworkURL
            if let artworkURL {
                artworkTask = Task { [weak self] in
                    let nsImage = await ImagePipeline.shared.loadImage(from: artworkURL, maxPixelSize: 600)
                    guard let self,
                          !Task.isCancelled,
                          self.activeOwnerToken == token,
                          self.currentArtworkURL == artworkURL,
                          let nsImage else {
                        return
                    }
                    let size = nsImage.size
                    self.currentArtwork = MPMediaItemArtwork(boundsSize: size) { _ in nsImage }
                    self.publishLatestInfo()
                }
            }
        }

        publishLatestInfo()
        return token
    }

    func updateProgress(duration: Double, elapsed: Double, rate: Double, isPlaying: Bool, ownerToken: UUID? = nil) {
        guard handlers != nil else { return }
        if let ownerToken, ownerToken != activeOwnerToken { return }
        if duration.isFinite && duration >= 0 { latestDuration = duration }
        if elapsed.isFinite && elapsed >= 0 { latestElapsed = elapsed }
        if rate.isFinite && rate > 0 { latestRate = rate }
        latestIsPlaying = isPlaying
        publishLatestInfo()
    }

    func updateNextTrackHandler(_ onNextTrack: (() -> Void)?, ownerToken: UUID? = nil) {
        guard handlers != nil else { return }
        if let ownerToken, ownerToken != activeOwnerToken { return }
        handlers?.onNextTrack = onNextTrack
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled = (onNextTrack != nil)
    }

    func deactivate(ownerToken: UUID? = nil) {
        if let ownerToken, ownerToken != activeOwnerToken { return }
        artworkTask?.cancel()
        artworkTask = nil
        activeOwnerToken = nil
        handlers = nil
        currentTitle = ""
        currentSubtitle = ""
        currentArtwork = nil
        currentArtworkURL = nil
        latestDuration = 0
        latestElapsed = 0
        latestRate = 1.0
        latestIsPlaying = false

        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped

        let cmd = MPRemoteCommandCenter.shared()
        cmd.playCommand.isEnabled = false
        cmd.pauseCommand.isEnabled = false
        cmd.togglePlayPauseCommand.isEnabled = false
        cmd.skipForwardCommand.isEnabled = false
        cmd.skipBackwardCommand.isEnabled = false
        cmd.changePlaybackPositionCommand.isEnabled = false
        cmd.nextTrackCommand.isEnabled = false
    }

    private func publishLatestInfo() {
        let center = MPNowPlayingInfoCenter.default()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentTitle,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(latestElapsed, 0),
            MPNowPlayingInfoPropertyPlaybackRate: latestIsPlaying ? max(latestRate, 0.1) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if !currentSubtitle.isEmpty {
            info[MPMediaItemPropertyArtist] = currentSubtitle
        }
        if latestDuration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = latestDuration
        }
        if let art = currentArtwork {
            info[MPMediaItemPropertyArtwork] = art
        }
        center.nowPlayingInfo = info
        center.playbackState = latestIsPlaying ? .playing : .paused
    }

    private func registerCommandTargetsIfNeeded(hasNextTrack: Bool) {
        let cmd = MPRemoteCommandCenter.shared()
        cmd.playCommand.isEnabled = true
        cmd.pauseCommand.isEnabled = true
        cmd.togglePlayPauseCommand.isEnabled = true
        cmd.skipForwardCommand.isEnabled = true
        cmd.skipBackwardCommand.isEnabled = true
        cmd.changePlaybackPositionCommand.isEnabled = true
        cmd.nextTrackCommand.isEnabled = hasNextTrack

        guard !hasRegisteredTargets else { return }
        hasRegisteredTargets = true

        cmd.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onPlay() }
            return .success
        }

        cmd.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onPause() }
            return .success
        }

        cmd.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onTogglePlayPause() }
            return .success
        }

        cmd.skipForwardCommand.preferredIntervals = [10]
        cmd.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in self?.handlers?.onSkipForward(interval) }
            return .success
        }

        cmd.skipBackwardCommand.preferredIntervals = [10]
        cmd.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in self?.handlers?.onSkipBackward(interval) }
            return .success
        }

        cmd.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let pos = posEvent.positionTime
            guard pos.isFinite && pos >= 0 else { return .commandFailed }
            Task { @MainActor in self?.handlers?.onSeekTo(pos) }
            return .success
        }

        cmd.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onNextTrack?() }
            return .success
        }
    }
}
