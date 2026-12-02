import Foundation
import AppKit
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
    private var hasRegisteredTargets = false
    private var currentTitle: String = ""
    private var currentSubtitle: String = ""
    private var currentArtwork: MPMediaItemArtwork?
    private var currentArtworkURL: URL?

    private init() {}

    func activate(
        title: String,
        subtitle: String?,
        artworkURL: URL?,
        duration: Double,
        elapsed: Double,
        rate: Double,
        isPlaying: Bool,
        handlers: Handlers
    ) {
        self.handlers = handlers
        self.currentTitle = title
        self.currentSubtitle = subtitle ?? ""
        registerCommandTargetsIfNeeded(hasNextTrack: handlers.onNextTrack != nil)

        if currentArtworkURL != artworkURL {
            currentArtwork = nil
            currentArtworkURL = artworkURL
            if let artworkURL {
                Task { [weak self] in
                    guard let self else { return }
                    if let nsImage = await ImagePipeline.shared.loadImage(from: artworkURL, maxPixelSize: 600),
                       self.currentArtworkURL == artworkURL {
                        let size = nsImage.size
                        self.currentArtwork = MPMediaItemArtwork(boundsSize: size) { _ in nsImage }
                        self.publishInfo(duration: duration, elapsed: elapsed, rate: rate, isPlaying: isPlaying)
                    }
                }
            }
        }

        publishInfo(duration: duration, elapsed: elapsed, rate: rate, isPlaying: isPlaying)
    }

    func updateProgress(duration: Double, elapsed: Double, rate: Double, isPlaying: Bool) {
        guard handlers != nil else { return }
        publishInfo(duration: duration, elapsed: elapsed, rate: rate, isPlaying: isPlaying)
    }

    func deactivate() {
        handlers = nil
        currentTitle = ""
        currentSubtitle = ""
        currentArtwork = nil
        currentArtworkURL = nil
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped

        let cmd = MPRemoteCommandCenter.shared()
        cmd.nextTrackCommand.isEnabled = false
    }

    private func publishInfo(duration: Double, elapsed: Double, rate: Double, isPlaying: Bool) {
        let center = MPNowPlayingInfoCenter.default()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentTitle,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(elapsed, 0),
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? max(rate, 0.1) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if !currentSubtitle.isEmpty {
            info[MPMediaItemPropertyArtist] = currentSubtitle
        }
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let art = currentArtwork {
            info[MPMediaItemPropertyArtwork] = art
        }
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }

    private func registerCommandTargetsIfNeeded(hasNextTrack: Bool) {
        let cmd = MPRemoteCommandCenter.shared()
        cmd.nextTrackCommand.isEnabled = hasNextTrack

        guard !hasRegisteredTargets else { return }
        hasRegisteredTargets = true

        cmd.playCommand.isEnabled = true
        cmd.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onPlay() }
            return .success
        }

        cmd.pauseCommand.isEnabled = true
        cmd.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onPause() }
            return .success
        }

        cmd.togglePlayPauseCommand.isEnabled = true
        cmd.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onTogglePlayPause() }
            return .success
        }

        cmd.skipForwardCommand.isEnabled = true
        cmd.skipForwardCommand.preferredIntervals = [10]
        cmd.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in self?.handlers?.onSkipForward(interval) }
            return .success
        }

        cmd.skipBackwardCommand.isEnabled = true
        cmd.skipBackwardCommand.preferredIntervals = [10]
        cmd.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in self?.handlers?.onSkipBackward(interval) }
            return .success
        }

        cmd.changePlaybackPositionCommand.isEnabled = true
        cmd.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let pos = posEvent.positionTime
            Task { @MainActor in self?.handlers?.onSeekTo(pos) }
            return .success
        }

        cmd.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onNextTrack?() }
            return .success
        }
    }
}
